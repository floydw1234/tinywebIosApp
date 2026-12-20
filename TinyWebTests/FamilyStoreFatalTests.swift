import XCTest
@testable import TinyWeb

/// shim-familystore-fatal-visible (iOS slice, mirroring the Android
/// `FamilyStoreFatalTest`): a present-but-unreadable persisted family
/// store is fatal — it never decodes to an empty/partial substitute,
/// no write path overwrites it, and the app gate blocks instead of
/// falling back to an in-memory store. A genuinely absent store
/// (first run) still starts clean.
final class FamilyStoreFatalTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SodiumKit.initialize()
    }

    // MARK: Fakes

    private struct StubError: Error {}

    /// Persisting fake whose load can be made to throw (the
    /// present-but-unreadable record) and which records every write
    /// so tests can prove nothing was overwritten while fatal.
    private final class FlakyFamilyPersisting: FamilyPersisting, @unchecked Sendable {
        var loadError: Error?
        var stored: FamilyPersistedState?
        private(set) var saveCount = 0
        private(set) var eraseCount = 0

        func loadState() throws -> FamilyPersistedState? {
            if let loadError { throw loadError }
            return stored
        }

        func saveState(_ state: FamilyPersistedState) throws {
            saveCount += 1
            stored = state
        }

        func eraseState() throws {
            eraseCount += 1
            stored = nil
        }
    }

    /// Legacy enrollment fake: absent (nil meta) by default;
    /// meta/seed reads can be made to throw (present-but-unreadable).
    private final class FlakyEnrollmentStore: EnrollmentStoring, @unchecked Sendable {
        var metaError: Error?
        var seedError: Error?
        var meta: EnrollmentMeta?

        func saveMemberSeed(_ seed: Data) throws {}
        func loadMemberSeed() throws -> Data? {
            if let seedError { throw seedError }
            return nil
        }
        func saveDeviceSeed(_ seed: Data) throws {}
        func loadDeviceSeed() throws -> Data? {
            if let seedError { throw seedError }
            return nil
        }
        func saveMeta(_ meta: EnrollmentMeta) throws { self.meta = meta }
        func loadMeta() throws -> EnrollmentMeta? {
            if let metaError { throw metaError }
            return meta
        }
        func resetEnrollment() throws {}
    }

    private func sampleMeta() -> EnrollmentMeta {
        EnrollmentMeta(
            displayName: "Amy", deviceLabel: "iPhone",
            memberPubkey: String(repeating: "aa", count: 32),
            devicePubkey: String(repeating: "bb", count: 32),
            phase: .enrolled)
    }

    private func sampleRecord() -> FamilyRecord {
        FamilyRecord(
            nodeURLString: "https://node-a.test/api", meta: sampleMeta(),
            memberSeed: Data([1, 2, 3]), deviceSeed: Data([4, 5, 6]))
    }

    private func expectOpenFatal(
        _ label: String, file: StaticString = #filePath, line: UInt = #line,
        _ body: () throws -> Void
    ) {
        XCTAssertThrowsError(try body(), label, file: file, line: line) { error in
            guard let failure = error as? FamilyStoreOpenException else {
                XCTFail("\(label): expected FamilyStoreOpenException, got \(error)", file: file, line: line)
                return
            }
            XCTAssertEqual(failure.errorDescription, FamilyStoreOpenException.blockingMessage, label, file: file, line: line)
            XCTAssertEqual(error.localizedDescription, FamilyStoreOpenException.blockingMessage, label, file: file, line: line)
        }
    }

    // MARK: Absent vs unreadable at the owner

    func testAbsentStoreOpensCleanAsEmptyFamilies() throws {
        let persisting = FlakyFamilyPersisting()
        let store = try FamilyStore(persisting: persisting, legacyStore: nil)
        XCTAssertTrue(store.families.isEmpty)
        XCTAssertNil(store.activeFamilyId)
        XCTAssertNil(store.openFailure)
    }

    func testUnreadableStoreThrowsOpenExceptionAtTheOwner() {
        let persisting = FlakyFamilyPersisting()
        persisting.loadError = StubError()
        expectOpenFatal("unreadable persisted record") {
            _ = try FamilyStore(persisting: persisting, legacyStore: nil)
        }
    }

    func testValidStateRoundTripsThroughThePersistingLayer() throws {
        let persisting = FlakyFamilyPersisting()
        let store = try FamilyStore(persisting: persisting, legacyStore: nil)
        let record = sampleRecord()
        _ = try store.addFamily(record)
        XCTAssertEqual(persisting.saveCount, 1)

        let reopened = try FamilyStore(persisting: persisting, legacyStore: nil)
        XCTAssertEqual(reopened.families, [record])
        XCTAssertEqual(reopened.activeFamilyId, record.id)
    }

    // MARK: Blob strictness (whole-decode: no record is dropped)

    private func blobJSON(mutate: (inout [String: Any]) -> Void) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let stable = sampleRecord()
        let stableState = FamilyPersistedState(
            families: [stable], activeFamilyId: stable.id, legacyFamilyId: nil)
        let data = try encoder.encode(stableState)
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any])
        mutate(&object)
        return try JSONSerialization.data(withJSONObject: object)
    }

    func testMalformedFamilyRecordFailsTheWholeDecode() throws {
        let missingID = try blobJSON { object in
            var families = object["families"] as? [[String: Any]] ?? []
            families[0].removeValue(forKey: "id")
            object["families"] = families
        }
        XCTAssertThrowsError(try JSONDecoder().decode(FamilyPersistedState.self, from: missingID))

        let badSeed = try blobJSON { object in
            var families = object["families"] as? [[String: Any]] ?? []
            families[0]["memberSeed"] = "!!!not-base64!!!"
            object["families"] = families
        }
        XCTAssertThrowsError(try JSONDecoder().decode(FamilyPersistedState.self, from: badSeed))

        let badPhase = try blobJSON { object in
            var families = object["families"] as? [[String: Any]] ?? []
            var meta = families[0]["meta"] as? [String: Any] ?? [:]
            meta["phase"] = "bogus-phase"
            families[0]["meta"] = meta
            object["families"] = families
        }
        XCTAssertThrowsError(try JSONDecoder().decode(FamilyPersistedState.self, from: badPhase))
    }

    func testOlderBlobWithAbsentOptionalFieldsStillLoadsWithDefaults() throws {
        let older = try blobJSON { object in
            var families = object["families"] as? [[String: Any]] ?? []
            families[0].removeValue(forKey: "kind")
            families[0].removeValue(forKey: "memberSeed")
            families[0].removeValue(forKey: "deviceSeed")
            object["families"] = families
            object.removeValue(forKey: "legacyFamilyId")
        }
        let decoded = try JSONDecoder().decode(FamilyPersistedState.self, from: older)
        XCTAssertEqual(decoded.families.count, 1)
        XCTAssertEqual(decoded.families[0].kind, .home)
        XCTAssertNil(decoded.families[0].memberSeed)
        XCTAssertNil(decoded.families[0].deviceSeed)
    }

    func testFriendlyErrorShowsOnlyTheBlockingMessageForOpenFailure() {
        let failure = FamilyStoreOpenException(cause: StubError())
        XCTAssertEqual(
            FriendlyError.message(for: failure),
            FamilyStoreOpenException.blockingMessage)
    }

    // MARK: Failed-open write refusal + reopen + erase

    private func failedStore(
        persisting: FlakyFamilyPersisting
    ) -> FamilyStore {
        FamilyStore.failedOpen(
            persisting: persisting, legacyStore: nil,
            failure: FamilyStoreOpenException(causeDescription: "test"))
    }

    func testFailedOpenRefusesEveryWriteAndPersistsNothing() {
        let persisting = FlakyFamilyPersisting()
        persisting.loadError = StubError()
        let store = failedStore(persisting: persisting)
        let record = sampleRecord()

        // A refused write must leave the in-memory state exactly as
        // it was (empty): no phantom family may become visible to
        // reads merely because the write was attempted.
        func assertStillEmpty(_ label: String) {
            XCTAssertTrue(store.families.isEmpty, label)
            XCTAssertNil(store.activeFamilyId, label)
            XCTAssertNil(store.activeRecord, label)
            XCTAssertNil(store.record(id: record.id), label)
        }

        expectOpenFatal("addFamily") { _ = try store.addFamily(record) }
        assertStillEmpty("addFamily refusal leaves no phantom family")
        expectOpenFatal("updateFamily") { try store.updateFamily(record) }
        assertStillEmpty("updateFamily refusal leaves state unchanged")
        expectOpenFatal("setActive") { try store.setActive(id: record.id) }
        assertStillEmpty("setActive refusal leaves state unchanged")
        expectOpenFatal("removeFamily") { try store.removeFamily(id: record.id) }
        assertStillEmpty("removeFamily refusal leaves state unchanged")
        expectOpenFatal("migrateIfNeeded") {
            _ = try store.migrateIfNeeded(
                defaultNodeURL: URL(string: "https://node-a.test/api")!)
        }
        assertStillEmpty("migrateIfNeeded refusal leaves state unchanged")
        expectOpenFatal("scoped saveMeta") {
            try store.store(for: record.id).saveMeta(sampleMeta())
        }
        assertStillEmpty("scoped saveMeta refusal leaves state unchanged")
        expectOpenFatal("scoped resetEnrollment") {
            try store.store(for: record.id).resetEnrollment()
        }
        assertStillEmpty("scoped resetEnrollment refusal leaves state unchanged")

        XCTAssertEqual(persisting.saveCount, 0, "no write may overwrite the unreadable record")
        XCTAssertEqual(persisting.eraseCount, 0)
        XCTAssertTrue(store.families.isEmpty)
        XCTAssertNotNil(store.openFailure)
    }

    func testReopenRecoversOnlyWhenTheRecordOpensAgain() throws {
        let persisting = FlakyFamilyPersisting()
        persisting.loadError = StubError()
        let store = failedStore(persisting: persisting)

        expectOpenFatal("reopen while still unreadable") { try store.reopen() }
        XCTAssertNotNil(store.openFailure)

        let record = sampleRecord()
        persisting.loadError = nil
        persisting.stored = FamilyPersistedState(
            families: [record], activeFamilyId: record.id, legacyFamilyId: nil)
        try store.reopen()

        XCTAssertNil(store.openFailure)
        XCTAssertEqual(store.families, [record])
        // Writes work again on the healthy store.
        _ = try store.addFamily(sampleRecord())
        XCTAssertEqual(persisting.saveCount, 1)
    }

    func testEraseAllIsTheOnlyDiscardOfTheUnreadableRecord() throws {
        let persisting = FlakyFamilyPersisting()
        persisting.loadError = StubError()
        let store = failedStore(persisting: persisting)

        try store.eraseAll()

        XCTAssertEqual(persisting.eraseCount, 1)
        XCTAssertNil(persisting.stored)
        XCTAssertNil(store.openFailure)
        XCTAssertTrue(store.families.isEmpty)
        // After erase the store is the absent/fresh state: writes work.
        _ = try store.addFamily(sampleRecord())
        XCTAssertEqual(store.families.count, 1)
    }

    func testReopenOnAHealthyStoreIsANoOp() throws {
        let store = FamilyStore.inMemory(legacyStore: nil)
        _ = try store.addFamily(sampleRecord())
        try store.reopen()
        XCTAssertEqual(store.families.count, 1)
        XCTAssertNil(store.openFailure)
    }

    // MARK: Legacy migration: absent vs present-but-unreadable

    func testAbsentLegacyIdentityMigratesNothing() throws {
        let legacy = FlakyEnrollmentStore()
        let store = FamilyStore.inMemory(legacyStore: legacy)
        let migrated = try store.migrateIfNeeded(
            defaultNodeURL: URL(string: "https://node-a.test/api")!)
        XCTAssertNil(migrated)
        XCTAssertTrue(store.families.isEmpty)
    }

    func testUnreadableLegacyMetaFailsTheOpenInsteadOfMigratingToNone() {
        let legacy = FlakyEnrollmentStore()
        legacy.metaError = StubError()
        let store = FamilyStore.inMemory(legacyStore: legacy)
        expectOpenFatal("corrupt legacy meta") {
            _ = try store.migrateIfNeeded(
                defaultNodeURL: URL(string: "https://node-a.test/api")!)
        }
        XCTAssertTrue(store.families.isEmpty)
    }

    func testUnreadableLegacySeedFailsTheOpenAndStaysRetryable() throws {
        let legacy = FlakyEnrollmentStore()
        legacy.meta = sampleMeta()
        legacy.seedError = StubError()
        let store = FamilyStore.inMemory(legacyStore: legacy)
        let node = URL(string: "https://node-a.test/api")!
        expectOpenFatal("corrupt legacy seed") {
            _ = try store.migrateIfNeeded(defaultNodeURL: node)
        }
        XCTAssertTrue(store.families.isEmpty)

        // The failed attempt must not mark migration done: once the
        // legacy record reads again, migration succeeds.
        legacy.seedError = nil
        let migrated = try store.migrateIfNeeded(defaultNodeURL: node)
        XCTAssertNotNil(migrated)
        XCTAssertEqual(store.families.count, 1)
    }

    // MARK: AppModel gate

    private final class RequestCounter: @unchecked Sendable {
        var count = 0
    }

    @MainActor
    private func makeModel(
        familyStore: FamilyStore, counter: RequestCounter
    ) -> AppModel {
        let client = TinyWebClient(
            configuration: TinyWebClientConfiguration(
                baseURL: URL(string: "https://node-a.test/api")!,
                apiKey: "unit-test-key"
            ),
            transport: { request in
                counter.count += 1
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 404,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"])!
                return (Data(#"{"error":"unexpected"}"#.utf8), response)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
        let manager = EnrollmentManager(
            store: InMemoryEnrollmentStore(), client: client,
            now: { 1_700_000_000 })
        let sessions = GroupSessionManager(
            identityProvider: { try manager.identity() },
            stateFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("tw-fatal-\(UUID().uuidString).json")
        )
        return AppModel(
            enrollmentManager: manager,
            groupSessions: sessions,
            configuration: client.configuration,
            familyStore: familyStore
        )
    }

    @MainActor
    func testAppModelBlocksOnFatalAndBootstrapIsInert() async {
        let persisting = FlakyFamilyPersisting()
        persisting.loadError = StubError()
        let counter = RequestCounter()
        let model = makeModel(
            familyStore: failedStore(persisting: persisting), counter: counter)

        XCTAssertEqual(
            model.storeFatalMessage, FamilyStoreOpenException.blockingMessage)
        XCTAssertEqual(
            model.familyStore.openFailure?.errorDescription,
            FamilyStoreOpenException.blockingMessage)

        await model.bootstrap()

        XCTAssertEqual(
            model.storeFatalMessage, FamilyStoreOpenException.blockingMessage,
            "bootstrap must not clear or bypass the fatal gate")
        XCTAssertNil(model.signedClient)
        XCTAssertNil(model.meta)
        XCTAssertEqual(persisting.saveCount, 0, "nothing may be persisted over the unreadable record")
        XCTAssertEqual(counter.count, 0, "no wire call may proceed while fatal")
    }

    @MainActor
    func testVoIPWakeRefusesOnFatalWithoutWireOrIdentityUse() async {
        let persisting = FlakyFamilyPersisting()
        persisting.loadError = StubError()
        let counter = RequestCounter()
        let model = makeModel(
            familyStore: failedStore(persisting: persisting), counter: counter)

        let decision = await model.wakes.handleVoIPWake()

        XCTAssertEqual(decision, .reportPlaceholder)
        XCTAssertEqual(counter.count, 0)
        XCTAssertNil(model.signedClient)
    }

    @MainActor
    func testRetryStoreOpenRestoresOnceTheRecordOpens() async {
        let persisting = FlakyFamilyPersisting()
        persisting.loadError = StubError()
        let store = failedStore(persisting: persisting)
        let counter = RequestCounter()
        let model = makeModel(familyStore: store, counter: counter)
        XCTAssertNotNil(model.storeFatalMessage)

        await model.retryStoreOpen()
        XCTAssertEqual(
            model.storeFatalMessage, FamilyStoreOpenException.blockingMessage,
            "retry against a still-unreadable record stays blocked")
        XCTAssertEqual(persisting.saveCount, 0)

        // Record becomes readable as genuinely absent (fresh): retry
        // clears the gate and bootstrap proceeds to first-run.
        persisting.loadError = nil
        persisting.stored = nil
        await model.retryStoreOpen()

        XCTAssertNil(model.storeFatalMessage)
        XCTAssertNil(store.openFailure)
        XCTAssertEqual(model.joining.statusText, "Not enrolled yet.")
        XCTAssertTrue(model.families.isEmpty)
    }

    @MainActor
    func testEraseViaResetEnrollmentClearsTheFatalGate() {
        let persisting = FlakyFamilyPersisting()
        persisting.loadError = StubError()
        let store = failedStore(persisting: persisting)
        let counter = RequestCounter()
        let model = makeModel(familyStore: store, counter: counter)
        XCTAssertNotNil(model.storeFatalMessage)

        model.resetEnrollment()

        XCTAssertNil(model.storeFatalMessage)
        XCTAssertNil(store.openFailure)
        XCTAssertEqual(persisting.eraseCount, 1)
        XCTAssertNil(model.meta)
        XCTAssertNil(model.signedClient)
        XCTAssertTrue(model.families.isEmpty)
    }

    @MainActor
    func testHealthyModelHasNoFatalGateAfterBootstrap() async throws {
        let families = FamilyStore.inMemory(
            legacyStore: InMemoryEnrollmentStore())
        let counter = RequestCounter()
        let model = makeModel(familyStore: families, counter: counter)
        XCTAssertNil(model.storeFatalMessage)
        await model.bootstrap()
        XCTAssertNil(model.storeFatalMessage)
        XCTAssertEqual(model.shellRoute, .startGate)
    }

    // MARK: Source wiring (mirrors the Android slice's gate tests)

    private func source(
        _ relativePath: String, file: StaticString = #filePath
    ) -> String {
        let testFile = URL(fileURLWithPath: String(describing: file))
        let root = testFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let url = root.appendingPathComponent(relativePath)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            XCTFail("source not readable: \(url.path)", file: file, line: #line)
            return ""
        }
        return text
    }

    private func slice(
        _ text: String, _ startMarker: String, _ endMarker: String,
        file: StaticString = #filePath, line: UInt = #line
    ) -> String {
        guard let start = text.range(of: startMarker),
              let end = text.range(of: endMarker, range: start.upperBound..<text.endIndex)
        else {
            XCTFail("slice markers not found: \(startMarker) … \(endMarker)", file: file, line: line)
            return ""
        }
        return String(text[start.lowerBound..<end.lowerBound])
    }

    func testStoreOwnerNeverSwallowsOpenFailureToEmptyOrInMemory() {
        let store = source("TinyWeb/Protocol/FamilyStore.swift")
        XCTAssertTrue(store.contains("throw FamilyStoreOpenException"))
        XCTAssertTrue(store.contains("ensureOpenLocked()"))
        XCTAssertTrue(store.contains("func reopen()"))
        XCTAssertTrue(store.contains("func eraseAll()"))
        XCTAssertFalse(
            store.contains("catch { return nil }"),
            "a load failure must never decode to absence")

        let model = source("TinyWeb/UI/AppModel.swift")
        XCTAssertFalse(
            model.contains("(try? FamilyStore()) ?? FamilyStore.inMemory"),
            "production construction must not substitute an in-memory store for a failed open")
        XCTAssertFalse(
            model.contains("try? familyStore.migrateIfNeeded"),
            "migration failure must reach the gate, not be swallowed")
        XCTAssertFalse(
            model.contains("try? created.migrateIfNeeded"),
            "migration failure must reach the gate, not be swallowed")
        XCTAssertFalse(
            model.contains("try? familyStore.updateFamily"),
            "registry writes must surface, never swallow")
        for owner in [model, source("TinyWeb/UI/JoiningModel.swift"), source("TinyWeb/UI/BackupModel.swift")] {
            XCTAssertNil(
                owner.range(of: #"try\? (host\??\.)?familyStore\.addFamily"#, options: .regularExpression),
                "registry writes must surface, never swallow")
        }
    }

    func testAppBlocksOnFatalAndNeverBuildsWireOrWritesOverUnreadableStore() {
        let model = source("TinyWeb/UI/AppModel.swift")
        XCTAssertTrue(model.contains("storeFatalMessage"))
        XCTAssertTrue(model.contains("func enterStoreFatal"))
        XCTAssertTrue(model.contains("func retryStoreOpen() async"))
        XCTAssertTrue(model.contains("try familyStore.reopen()"))
        XCTAssertTrue(model.contains("try familyStore.eraseAll()"))

        let signed = slice(
            model, "func buildSignedClient()", "func groupStateFile")
        XCTAssertTrue(
            signed.contains("guard storeFatalMessage == nil else { return }"),
            "no wire identity may be built while fatal")

        let surface = slice(model, "func surface(_ error: Error)", "private func surfaceMigrationError")
        XCTAssertTrue(
            surface.contains("error as? FamilyStoreOpenException"),
            "surface must route the fatal to the gate, not a banner")
        XCTAssertTrue(surface.contains("enterStoreFatal(failure)"))

        let app = source("TinyWeb/TinyWebApp.swift")
        XCTAssertTrue(app.contains("model.storeFatalMessage"))
        XCTAssertTrue(app.contains("struct StoreFatalView"))
        XCTAssertTrue(app.contains("model.retryStoreOpen()"))
        XCTAssertTrue(app.contains("model.resetEnrollment()"))
    }

    func testEnterStoreFatalStopsEveryProducerThisModelOwns() {
        let model = source("TinyWeb/UI/AppModel.swift")
        let gate = slice(
            model, "func enterStoreFatal", "public func retryStoreOpen()")
        XCTAssertTrue(gate.contains("cancelPolling()"), "gate must stop the enrollment poll")
        XCTAssertTrue(gate.contains("stopCallPolling()"), "gate must stop the call poll")
        XCTAssertTrue(gate.contains("stopGamePolling()"), "gate must stop the game poll")
        XCTAssertTrue(gate.contains("stopParentInvite()"), "gate must stop the parent-invite poll")
        XCTAssertTrue(gate.contains("stopJoinerPresence()"), "gate must stop joiner presence")
        XCTAssertTrue(gate.contains("locationPublisher.stop()"), "gate must stop location publishing")
        XCTAssertTrue(gate.contains("signedClient = nil"), "gate must drop the wire identity")

        let callStop = slice(
            source("TinyWeb/UI/CallsModel.swift"), "public func stopCallPolling()", "public func pollCallSignalsOnce()")
        XCTAssertTrue(callStop.contains("callPollTask?.cancel()"))
        let enrollStop = slice(
            source("TinyWeb/UI/JoiningModel.swift"), "public func cancelPolling()", "public func checkNow()")
        XCTAssertTrue(enrollStop.contains("pollTask?.cancel()"))
    }

    func testPollLoopsRouteFatalToGateInsteadOfSwallowingIt() {
        let pending = slice(
            source("TinyWeb/UI/JoiningModel.swift"), "public func startPolling()", "public func cancelPolling()")
        let pendingFatal = pending.range(of: "catch let failure as FamilyStoreOpenException")
        let pendingGeneric = pending.range(of: "} catch {")
        XCTAssertNotNil(pendingFatal, "enrollment poll must catch the fatal specifically")
        XCTAssertNotNil(pendingGeneric)
        if let pendingFatal, let pendingGeneric {
            XCTAssertLessThan(pendingFatal.lowerBound, pendingGeneric.lowerBound,
                              "fatal catch must precede the generic catch")
        }
        XCTAssertTrue(pending.contains("enterStoreFatal(failure)"))

        let call = slice(
            source("TinyWeb/UI/CallsModel.swift"), "public func pollCallSignalsOnce()", "/// The call this family is in")
        let callFatal = call.range(of: "catch let failure as FamilyStoreOpenException")
        let callGeneric = call.range(of: "} catch {")
        XCTAssertNotNil(callFatal, "call poll must catch the fatal specifically")
        XCTAssertNotNil(callGeneric)
        if let callFatal, let callGeneric {
            XCTAssertLessThan(callFatal.lowerBound, callGeneric.lowerBound,
                              "fatal catch must precede the generic retry/log catch")
        }
        XCTAssertTrue(call.contains("enterStoreFatal(failure)"))
    }

    func testBackgroundProducersRefuseOnFatalBeforeAnyWireUse() {
        let model = source("TinyWeb/UI/WakesModel.swift")

        let wake = slice(model, "func handleVoIPWake()", "func setAppActive")
        let wakeGuard = wake.range(of: "guard storeFatalMessage == nil else")
        let identityRead = wake.range(of: "try activeIdentity()")
        XCTAssertNotNil(wakeGuard, "wake must refuse on the fatal")
        XCTAssertNotNil(identityRead)
        if let wakeGuard, let identityRead {
            XCTAssertLessThan(wakeGuard.lowerBound, identityRead.lowerBound,
                              "wake must refuse before reading identity or fetching signals")
        }
        XCTAssertTrue(wake.contains("return .reportPlaceholder"))

        let register = slice(model, "private func registerPendingPushToken()", "private func withWakeTimeout")
        XCTAssertTrue(
            register.contains("guard storeFatalMessage == nil else"),
            "push registration must refuse on the fatal")

        let location = source("TinyWeb/UI/LocationModel.swift")
        let publish = slice(location, "public func publishCurrentLocation", "public func setLocationSharing")
        let publishGuard = publish.range(of: "guard storeFatalMessage == nil else { return }")
        let tombGuard = publish.range(of: "public func publishLocationTombstone")
        XCTAssertNotNil(publishGuard, "location publish must refuse on the fatal")
        XCTAssertNotNil(tombGuard)
        if let publishGuard, let tombGuard {
            XCTAssertLessThan(publishGuard.lowerBound, tombGuard.lowerBound)
        }
        let tombstone = String(publish[tombGuard!.lowerBound...])
        XCTAssertTrue(
            tombstone.contains("guard storeFatalMessage == nil else { return }"),
            "location tombstone must open-check before publishing (Android 4ae49a9 analogue)")
    }
}

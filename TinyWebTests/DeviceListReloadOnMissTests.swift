import XCTest
@testable import TinyWeb

/// Reload-on-miss in `AppModel.devices(forMemberHex:)` (Wave 3,
/// ios-call-device-list-reload-on-miss): a member who joined after
/// the household roster was last loaded must be found by the next
/// call lookup, because the lookup reloads the roster ONCE on any
/// cache miss — not only when the roster is completely empty.
/// `householdDeviceCache` keeps exactly one writer
/// (`loadHouseholdMembers`); these tests exercise the read-through
/// at that same owner through `PretendBox`, counting
/// `GET /household/devices` asks so "exactly once, no loop, no
/// poll" and "a hit never reloads" are pinned, not assumed. One
/// fix here covers `CallsModel`, `GroupCallsModel` and `TVModel`,
/// which already share this lookup.
final class DeviceListReloadOnMissTests: XCTestCase {

    private let knownMember = String(repeating: "11", count: 32)
    private let knownDevice = String(repeating: "22", count: 32)
    private let newMember = String(repeating: "33", count: 32)
    private let newDevice = String(repeating: "44", count: 32)
    private let ghostMember = String(repeating: "55", count: 32)

    private func roster(_ members: [(member: String, devices: [String])]) -> String {
        let rows = members.map { entry in
            let devices = entry.devices.map {
                "{\"device_pubkey\":\"\($0)\",\"label\":\"Phone\",\"status\":\"active\","
                    + "\"issued_at\":1,\"expires_at\":0,\"revoked_at\":null}"
            }.joined(separator: ",")
            return "{\"member\":\"\(entry.member)\",\"parents\":[],\"devices\":[\(devices)]}"
        }.joined(separator: ",")
        return "{\"members\":[\(rows)]}"
    }

    private func householdAsks(_ box: PretendBox) -> Int {
        box.asked.filter { $0 == "/household/devices" }.count
    }

    /// A phone whose roster was already loaded with only the known
    /// member — the state every call lookup used to trust forever.
    @MainActor
    private func loadedPhone(_ box: PretendBox) async throws -> AppModel {
        let (model, _) = try await box.phone()
        box.answer("/household/devices", roster([(knownMember, [knownDevice])]))
        await model.loadHouseholdMembers()
        XCTAssertEqual(model.knownDevices(forMemberHex: knownMember), [knownDevice])
        return model
    }

    @MainActor
    func testMemberWhoJoinedAfterLastLoadIsFoundOnNextLookup() async throws {
        let box = PretendBox()
        let model = try await loadedPhone(box)
        // The newcomer enrolls; the box now serves them too, but
        // this phone's cache still predates the join.
        box.answer("/household/devices", roster([
            (knownMember, [knownDevice]), (newMember, [newDevice]),
        ]))
        let asksBefore = householdAsks(box)
        let devices = await model.devices(forMemberHex: newMember)
        XCTAssertEqual(devices, [newDevice],
                       "a cache miss must reload once and find the member who joined after the last load")
        XCTAssertEqual(householdAsks(box) - asksBefore, 1,
                       "the miss reloads exactly once — no loop, no poll")
    }

    @MainActor
    func testCacheHitDoesNotReload() async throws {
        let box = PretendBox()
        let model = try await loadedPhone(box)
        let asksBefore = householdAsks(box)
        let devices = await model.devices(forMemberHex: knownMember)
        XCTAssertEqual(devices, [knownDevice])
        XCTAssertEqual(householdAsks(box) - asksBefore, 0,
                       "a hit is served from the cache without touching the box")
    }

    @MainActor
    func testStillUnknownAfterOneReloadReturnsEmptyAndReloadsExactlyOncePerLookup() async throws {
        let box = PretendBox()
        let model = try await loadedPhone(box)
        var asksBefore = householdAsks(box)
        var devices = await model.devices(forMemberHex: ghostMember)
        XCTAssertEqual(devices, [],
                       "a member the fresh roster still does not list has no device — the call refuses honestly")
        XCTAssertEqual(householdAsks(box) - asksBefore, 1,
                       "one lookup pays exactly one reload, never a retry loop")
        asksBefore = householdAsks(box)
        devices = await model.devices(forMemberHex: ghostMember)
        XCTAssertEqual(devices, [])
        XCTAssertEqual(householdAsks(box) - asksBefore, 1,
                       "each lookup is bounded to one reload; nothing polls in between")
    }

    @MainActor
    func testFailedReloadSurfacesWarningAndReturnsEmpty() async throws {
        let box = PretendBox()
        let model = try await loadedPhone(box)
        box.broken = ["/household/devices"]
        model.warningMessage = nil
        let devices = await model.devices(forMemberHex: ghostMember)
        XCTAssertEqual(devices, [],
                       "a failed reload must not masquerade as a found device")
        XCTAssertTrue(model.warningMessage?.contains("Could not load household members") == true,
                      "the failure surfaces via warningMessage, not a silent fallback")
    }
}

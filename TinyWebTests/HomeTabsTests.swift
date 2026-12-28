import XCTest
@testable import TinyWeb

/// Everything that takes a person somewhere lands in the right tab, and
/// the other tabs keep their place.
@MainActor
final class HomeTabsTests: XCTestCase {
    private let kim = String(repeating: "aa", count: 32)
    private let hood = "https://home.test/api/d/hood"
    private let otherHood = "https://home.test/api/d/other"

    private func phone(neighborhoods: [NeighborhoodMembership] = []) async throws -> AppModel {
        try await PretendBox().phone(neighborhoods: neighborhoods).model
    }

    func testItStartsInChatsAndEachTabKeepsItsPlace() async throws {
        let model = try await phone()
        XCTAssertEqual(model.shownTab, .chats)
        model.push(.chat(kim))
        model.show(.more)
        model.push(.settings)
        XCTAssertEqual(model.path(in: .chats), [.chat(kim)])
        XCTAssertEqual(model.path(in: .more), [.settings])
        model.show(.chats)
        XCTAssertEqual(model.path(in: .chats), [.chat(kim)])
    }

    /// From the map in More, or from the person's own screen.
    func testMessageThisPersonOpensTheirChatInChats() async throws {
        let model = try await phone()
        model.go(to: [.familyMap(centeredOn: nil)], in: .more)
        model.openChat(with: kim)
        XCTAssertEqual(model.shownTab, .chats)
        XCTAssertEqual(model.path(in: .chats), [.chat(kim)])
        XCTAssertEqual(model.path(in: .more), [.familyMap(centeredOn: nil)])
        model.push(.person(kim))
        model.openChat(with: kim)
        XCTAssertEqual(model.path(in: .chats), [.chat(kim)], "back in the chat, not on top of it")
    }

    func testATabThatIsSwitchedOffIsNeverOnScreen() async throws {
        let model = try await phone()
        model.tookFamilyName(FamilyConfig(enabledApps: ["photos", "calendar"]))
        XCTAssertEqual(model.visibleTabs, [.photos, .calendar, .games, .more])
        XCTAssertEqual(model.shownTab, .photos)
        // What would open there opens where the person is.
        model.show(.more)
        model.push(.settings)
        model.openChat(with: kim)
        XCTAssertEqual(model.shownTab, .more)
        XCTAssertEqual(model.path(in: .more), [.settings, .chat(kim)])
        // The tab they had picked is back when the family switches it on.
        model.show(.calendar)
        model.tookFamilyName(FamilyConfig(enabledApps: []))
        XCTAssertEqual(model.shownTab, .games)
        model.tookFamilyName(.unrestricted)
        XCTAssertEqual(model.shownTab, .calendar)
    }

    /// It looks for phones nearby, and two of them would stop each other.
    func testAddSomeoneClosesWhenItsTabIsLeft() async throws {
        let model = try await phone()
        model.push(.addSomeone)
        model.show(.more)
        XCTAssertEqual(model.path(in: .chats), [])
        model.push(.addSomeone)
        model.show(.more)
        XCTAssertEqual(model.path(in: .more), [.addSomeone], "the same tab again")
    }

    func testANeighborhoodThatIsGoneTakesOnlyItsOwnScreens() async throws {
        let model = try await phone(neighborhoods: [
            NeighborhoodMembership(hoodBaseURLString: hood),
            NeighborhoodMembership(hoodBaseURLString: otherHood),
        ])
        model.push(.chat(kim))
        model.go(
            to: [.neighborhoodList, .neighborhood(hood), .inNeighborhood(hood, .events)], in: .more)
        model.closeNeighborhood(hoodBaseURLString: otherHood)
        XCTAssertEqual(model.path(in: .more).count, 3)
        model.closeNeighborhood(hoodBaseURLString: hood)
        XCTAssertEqual(model.path(in: .more), [.neighborhoodList])
        XCTAssertEqual(model.path(in: .chats), [.chat(kim)])
    }

    /// Another family's screens never stay open over this one's.
    func testAFamilyThatGoesOffScreenStartsAtTheFirstTabNextTime() async throws {
        let model = try await phone()
        model.go(to: [.settings], in: .more)
        model.leaveScreen()
        XCTAssertEqual(model.shownTab, .chats)
        XCTAssertTrue(model.paths.isEmpty)
    }

    /// Times are stored under these on phones in use: a new name would
    /// make everything old new again.
    func testTheStoredNamesOfWhatWasSeenDoNotChange() {
        XCTAssertEqual(
            [HouseRoomID.livingRoom, .kitchen, .gameRoom, .frontDoor, .utilityRoom,
             .bedroom("aa"), .group("bb")].map(\.storageKey),
            ["livingRoom", "kitchen", "gameRoom", "frontDoor", "utilityRoom", "bedroom-aa", "group-bb"])
    }

    /// Words from when home was drawn as a house confused people.
    func testNoScreenNamesARoom() throws {
        let app = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("TinyWeb")
        let text = try NSRegularExpression(
            pattern: #"(?:Text|Label|Button|Section|navigationTitle|Message\s*=)\s*\(?\s*"([^"]*)""#)
        let room = try NSRegularExpression(
            pattern: #"\b(living room|kitchen|bedroom|game room|front door|utility room|intercom|photo wall|bulletin|voice lobby|couch)\b"#,
            options: .caseInsensitive)
        var read = 0
        for folder in ["UI", "Calls"] {
            let files = try FileManager.default.contentsOfDirectory(
                at: app.appendingPathComponent(folder), includingPropertiesForKeys: nil)
            for file in files where file.pathExtension == "swift" {
                let source = try String(contentsOf: file, encoding: .utf8)
                let all = NSRange(source.startIndex..., in: source)
                for match in text.matches(in: source, range: all) {
                    guard let range = Range(match.range(at: 1), in: source) else { continue }
                    let words = String(source[range])
                    read += 1
                    XCTAssertNil(
                        room.firstMatch(in: words, range: NSRange(words.startIndex..., in: words)),
                        "\(file.lastPathComponent): \(words)")
                }
            }
        }
        XCTAssertGreaterThan(read, 300)
    }
}

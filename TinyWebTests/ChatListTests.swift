import SwiftUI
import XCTest
@testable import TinyWeb

/// The list of chats: who stands in it, in which order, and the last
/// message of each.
final class ChatListTests: XCTestCase {
    private let me = String(repeating: "aa", count: 32)
    private let kim = String(repeating: "bb", count: 32)
    private let lee = String(repeating: "cc", count: 32)
    private let cousins = String(repeating: "0a", count: 16)

    private func message(from sender: String, to recipients: [String] = [], at time: UInt64,
                         group: String? = nil) throws -> Message {
        Message(header: MessageHeader(
            timestamp: time, senderPubkey: try TinyWebHex.decode(sender),
            recipientsPubkey: try recipients.map { try TinyWebHex.decode($0) },
            groupId: try group.map { try TinyWebHex.decode($0) }))
    }

    private func person(_ pubkey: String, _ name: String, last: UInt64? = nil) -> BedroomDoor {
        BedroomDoor(pubkeyHex: pubkey, name: name, isYou: false, presenceLabel: nil, lastMessageTimestamp: last)
    }

    private func group(_ id: String, _ name: String, bulletin: Bool = false) -> NodeGroup {
        NodeGroup(group_id: id, name: name, creator: me, created_at: 1, members: [me], bulletin: bulletin)
    }

    private func rows(
        _ layout: HouseLayout, lines: [HouseRoomID: ChatLine] = [:], unread: [HouseRoomID: Int] = [:]
    ) -> [ChatRow] {
        ChatList.rows(
            layout: layout, isClan: false, lines: lines, unread: unread,
            myPubkeyHex: me, names: [kim: "Kim", lee: "Lee"])
    }

    // MARK: Which chat a message is in

    func testTheNewestMessageOfEachChat() throws {
        let newest = ChatList.newest(in: [
            try message(from: kim, to: [me, kim], at: 10),
            try message(from: me, to: [me, kim], at: 12),
            try message(from: kim, to: [me, kim], at: 11),
            try message(from: lee, at: 5, group: cousins),
        ], myPubkeyHex: me)
        XCTAssertEqual(newest.count, 2)
        XCTAssertEqual(newest[.bedroom(kim)]?.header.timestamp, 12, "one I sent counts too")
        XCTAssertEqual(newest[.group(cousins)]?.header.timestamp, 5)
    }

    /// A parent's phone may hold what two others wrote to each other.
    func testAChatOfTwoOthersIsNotOneOfMine() throws {
        XCTAssertNil(ChatList.room(of: try message(from: kim, to: [kim, lee], at: 1), myPubkeyHex: me))
        XCTAssertNil(ChatList.room(of: try message(from: me, to: [me], at: 1), myPubkeyHex: me))
    }

    // MARK: The rows

    func testTheFamilyChatIsFirstThenWhoeverWroteLast() {
        let layout = HouseLayout(
            bedrooms: [person(kim, "Kim", last: 20), person(lee, "Lee"), person("dd", "Ann")],
            bulletin: group("01", "Living Room", bulletin: true),
            otherGroups: [group(cousins, "Cousins")])
        let list = rows(
            layout,
            lines: [.group(cousins): ChatLine(senderHex: kim, timestamp: 30, text: "see you there")],
            unread: [.group(cousins): 2])
        XCTAssertEqual(list.map(\.name), ["Family chat", "Cousins", "Kim", "Ann", "Lee"])
        XCTAssertEqual(list.map(\.destination), [.group("01"), .group(cousins), .chat(kim), .chat("dd"), .chat(lee)])
        XCTAssertEqual(list.map(\.unread), [0, 2, 0, 0, 0])
        XCTAssertEqual(list[1].preview, "Kim: see you there")
        XCTAssertEqual(list[2].timestamp, 20, "from the box, without the message itself")
        XCTAssertNil(list[4].timestamp)
    }

    func testWhatTheLastMessageReadsAs() {
        func preview(_ text: String?, from sender: String, isGroup: Bool = false) -> String? {
            ChatList.preview(
                ChatLine(senderHex: sender, timestamp: 1, text: text),
                isGroup: isGroup, myPubkeyHex: me, names: [kim: "Kim"])
        }
        XCTAssertEqual(preview("hi", from: kim), "hi")
        XCTAssertEqual(preview("hi", from: kim, isGroup: true), "Kim: hi")
        XCTAssertEqual(preview("hi", from: me), "You: hi")
        XCTAssertEqual(preview("hi", from: me, isGroup: true), "You: hi")
        // Not opened yet: say who, never something that can't be read.
        XCTAssertEqual(preview(nil, from: kim), "Kim sent a message")
        XCTAssertNil(preview(nil, from: me))
        let call = GroupCallNote(kind: .start, groupCallId: String(repeating: "ab", count: 16))
        XCTAssertEqual(preview(call.text, from: kim, isGroup: true), "Group call")
    }

    func testTheTimeTurnsIntoADayAndThenADate() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: 9)))
        func when(daysAgo: Int, hour: Int) throws -> String {
            let day = try XCTUnwrap(calendar.date(byAdding: .day, value: -daysAgo, to: now))
            let date = try XCTUnwrap(calendar.date(bySettingHour: hour, minute: 0, second: 0, of: day))
            return ChatList.when(UInt64(date.timeIntervalSince1970), now: now, calendar: calendar)
        }
        XCTAssertEqual(try when(daysAgo: 1, hour: 23), "Yesterday")
        let today = try when(daysAgo: 0, hour: 1)
        let lastWeek = try when(daysAgo: 3, hour: 12)
        let longAgo = try when(daysAgo: 40, hour: 12)
        XCTAssertEqual(Set([today, "Yesterday", lastWeek, longAgo]).count, 4)
    }

    func testAGroupWithoutANameIsCalledAfterWhoIsInIt() {
        XCTAssertEqual(ChatList.groupName(for: ["Ann", "Kim"]), "Ann, Kim")
        XCTAssertEqual(ChatList.groupName(for: ["Ann", "Kim", "Lee", "Max", "Pat"]), "Ann, Kim, Lee +2")
    }

    // MARK: On a phone

    @MainActor
    func testTheListShowsAMessageThisPhoneOpened() async throws {
        let box = PretendBox()
        let (model, mine) = try await box.phone()
        let friend = try SodiumKit.generateSignKeyPair()
        box.answer("/users", #"{"users":[{"pubkey":"\#(friend.publicKey.twHex)","username":"Kim"}]}"#)
        await model.loadUsers()
        let sent = try Messaging.makeDirectMessage(
            recipientPubkey: TinyWebHex.decode(mine), text: "dinner at six?",
            identity: TinyWebIdentity(member: friend, device: friend), timestamp: 1_700_000_100)
        box.answer("/messages/recent", MessageList(messages: [sent]).encoded())
        await model.loadHouseRecentMessages()
        XCTAssertEqual(model.chatRows.map(\.name), ["Kim"])
        XCTAssertEqual(model.chatRows.first?.preview, "dinner at six?")
        XCTAssertEqual(model.chatRows.first?.timestamp, 1_700_000_100)
    }

    // MARK: Large text

    /// A long name takes more lines and is never cut: the row grows, and
    /// stays inside the screen.
    @MainActor
    func testALongNameMakesTheRowTallerNotWider() {
        func height(_ name: String, _ size: DynamicTypeSize) -> CGFloat {
            let row = ChatRowView(row: ChatRow(
                kind: .person, room: .bedroom(kim), destination: .chat(kim), name: name,
                preview: nil, timestamp: nil, unread: 3))
            let host = UIHostingController(rootView: row.environment(\.dynamicTypeSize, size))
            let fitted = host.sizeThatFits(in: CGSize(width: 320, height: CGFloat.greatestFiniteMagnitude))
            XCTAssertLessThanOrEqual(fitted.width, 320.5, "\(name) at \(size)")
            return fitted.height
        }
        for size in [DynamicTypeSize.large, .xxxLarge, .accessibility1, .accessibility3, .accessibility5] {
            XCTAssertGreaterThan(
                height("Grandma Josephine Wilhelmina from Sacramento", size), height("Kim", size) + 5, "\(size)")
        }
    }
}

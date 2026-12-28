import Foundation

/// One row in Chats: the family chat, another group, or a person.
public struct ChatRow: Identifiable, Equatable {
    public enum Kind { case familyChat, group, person }

    public var kind: Kind
    /// What its count of new messages is kept under.
    public var room: HouseRoomID
    public var destination: HouseDestination
    public var name: String
    public var timestamp: UInt64?
    public var unread: Int

    public var id: HouseRoomID { room }
}

/// The list of chats, worked out from what the phone has loaded. Free of
/// views, storage and the network.
public enum ChatList {
    /// The family chat first, then the other groups, then people by name.
    static func rows(
        layout: HouseLayout, isClan: Bool, unread: [HouseRoomID: Int]
    ) -> [ChatRow] {
        func row(_ group: NodeGroup, _ kind: ChatRow.Kind) -> ChatRow {
            let room = HouseRoomID.group(group.group_id)
            return ChatRow(
                kind: kind, room: room, destination: .group(group.group_id),
                name: NeighborhoodPolicy.title(of: group, isClan: isClan),
                timestamp: nil, unread: unread[room] ?? 0)
        }
        let people = layout.bedrooms.map { person in
            ChatRow(
                kind: .person, room: person.room, destination: .chat(person.pubkeyHex),
                name: person.name, timestamp: person.lastMessageTimestamp,
                unread: unread[person.room] ?? 0)
        }
        return (layout.bulletin.map { [row($0, .familyChat)] } ?? [])
            + layout.otherGroups.map { row($0, .group) } + people
    }
}

extension AppModel {
    /// A helper gets the groups but no people (`houseLayout`).
    public var chatRows: [ChatRow] {
        ChatList.rows(layout: houseLayout, isClan: isClanFamily, unread: houseBadges)
    }
}

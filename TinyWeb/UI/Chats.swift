import Foundation

/// One row in Chats: the family chat, another group, or a person.
public struct ChatRow: Identifiable, Equatable {
    public enum Kind { case familyChat, group, person }

    public var kind: Kind
    /// What its count of new messages is kept under.
    public var room: HouseRoomID
    public var destination: HouseDestination
    public var name: String
    /// The last message in a few words.
    public var preview: String?
    public var timestamp: UInt64?
    public var unread: Int

    public var id: HouseRoomID { room }
}

/// The newest message of one chat, opened on this phone.
public struct ChatLine: Equatable {
    public var senderHex: String
    public var timestamp: UInt64
    /// Nil when this phone can't open it, or not yet: a group's keys come
    /// when its chat is opened.
    public var text: String?
}

/// The list of chats, worked out from what the phone has loaded. Free of
/// views, storage and the network.
public enum ChatList {
    /// Which chat a message is in; nil for one between two other people,
    /// which a parent may be able to read.
    static func room(of message: Message, myPubkeyHex: String) -> HouseRoomID? {
        if let groupId = message.header.groupId, !groupId.isEmpty { return .group(groupId.twHex) }
        let sender = message.header.senderPubkey.twHex
        let recipients = message.header.recipientsPubkey.map(\.twHex)
        if sender == myPubkeyHex {
            return recipients.first { $0 != myPubkeyHex }.map(HouseRoomID.bedroom)
        }
        return recipients.contains(myPubkeyHex) ? .bedroom(sender) : nil
    }

    static func newest(in messages: [Message], myPubkeyHex: String) -> [HouseRoomID: Message] {
        var newest: [HouseRoomID: Message] = [:]
        for message in messages {
            guard let room = room(of: message, myPubkeyHex: myPubkeyHex) else { continue }
            if let kept = newest[room], kept.header.timestamp >= message.header.timestamp { continue }
            newest[room] = message
        }
        return newest
    }

    static func preview(
        _ line: ChatLine, isGroup: Bool, myPubkeyHex: String?, names: [String: String]
    ) -> String? {
        let sender = names[line.senderHex] ?? TinyWebHex.short(line.senderHex)
        let isMine = line.senderHex == myPubkeyHex
        guard let text = line.text else {
            return isMine ? nil : "\(sender) sent a message"
        }
        if GroupCallNote.parse(text) != nil { return "Group call" }
        if isMine { return "You: \(text)" }
        return isGroup ? "\(sender): \(text)" : text
    }

    /// The family chat first, then whoever wrote last. People nobody has
    /// written with yet stand at the end, by name.
    static func rows(
        layout: HouseLayout, isClan: Bool, lines: [HouseRoomID: ChatLine],
        unread: [HouseRoomID: Int], myPubkeyHex: String?, names: [String: String]
    ) -> [ChatRow] {
        func row(_ group: NodeGroup, _ kind: ChatRow.Kind) -> ChatRow {
            let room = HouseRoomID.group(group.group_id)
            let line = lines[room]
            return ChatRow(
                kind: kind, room: room, destination: .group(group.group_id),
                name: NeighborhoodPolicy.title(of: group, isClan: isClan),
                preview: line.flatMap {
                    preview($0, isGroup: true, myPubkeyHex: myPubkeyHex, names: names)
                },
                timestamp: line?.timestamp, unread: unread[room] ?? 0)
        }
        let people = layout.bedrooms.map { person -> ChatRow in
            let line = lines[person.room]
            let last = max(line?.timestamp ?? 0, person.lastMessageTimestamp ?? 0)
            return ChatRow(
                kind: .person, room: person.room, destination: .chat(person.pubkeyHex),
                name: person.name,
                preview: line.flatMap {
                    preview($0, isGroup: false, myPubkeyHex: myPubkeyHex, names: names)
                },
                timestamp: last > 0 ? last : nil, unread: unread[person.room] ?? 0)
        }
        let others = (layout.otherGroups.map { row($0, .group) } + people).sorted {
            if $0.timestamp != $1.timestamp { return ($0.timestamp ?? 0) > ($1.timestamp ?? 0) }
            let byName = $0.name.localizedCaseInsensitiveCompare($1.name)
            if byName != .orderedSame { return byName == .orderedAscending }
            return $0.room.storageKey < $1.room.storageKey
        }
        return (layout.bulletin.map { [row($0, .familyChat)] } ?? []) + others
    }

    /// As in other messaging apps: the time today, then the day, then
    /// the date.
    static func when(_ timestamp: UInt64, now: Date = Date(), calendar: Calendar = .current) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(timestamp))
        let days = calendar.dateComponents(
            [.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        switch days {
        case 0: return date.formatted(date: .omitted, time: .shortened)
        case 1: return "Yesterday"
        case 2...6: return date.formatted(.dateTime.weekday(.wide))
        default: return date.formatted(date: .numeric, time: .omitted)
        }
    }

    /// A group made without a name is called after who is in it.
    static func groupName(for names: [String]) -> String {
        let shown = names.prefix(3).joined(separator: ", ")
        return names.count > 3 ? "\(shown) +\(names.count - 3)" : shown
    }
}

extension AppModel {
    /// A helper gets the groups but no people (`houseLayout`).
    public var chatRows: [ChatRow] {
        ChatList.rows(
            layout: houseLayout, isClan: isClanFamily, lines: chatLines,
            unread: houseBadges, myPubkeyHex: myPubkeyHex,
            names: Dictionary(
                users.map { ($0.pubkey, $0.username) }, uniquingKeysWith: { first, _ in first }))
    }

    /// Opens the newest message of each chat, on this phone, for the
    /// list. Not for a locked phone: opening a group's message changes
    /// what is stored for that group.
    func refreshChatLines() {
        guard !isClanFamily, let me = myPubkeyHex, let identity = try? activeIdentity(),
              phone?.voIPPushManager.isAppActive ?? true else { return }
        var lines: [HouseRoomID: ChatLine] = [:]
        for (room, message) in ChatList.newest(in: houseRecentMessages, myPubkeyHex: me) {
            let text: String?
            if case .group = room {
                text = groupSessions.decryptGroupMessage(message).text.map { MessagePayload.decode($0).text }
            } else {
                text = Messaging.decodeDirect(messages: [message], ourKeyPair: identity.member).first?.text
            }
            lines[room] = ChatLine(
                senderHex: message.header.senderPubkey.twHex,
                timestamp: message.header.timestamp, text: text)
        }
        tookChatLines(lines)
    }
}

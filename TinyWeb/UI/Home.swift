import Foundation

/// The tabs along the bottom, in the order they stand there. What a tab
/// is called is decided here, what it shows in `TabRoot` (HomeViews),
/// and when it is hidden in `FeatureRegistry.isTabVisible`.
public enum AppTab: String, CaseIterable, Identifiable {
    case chats, photos, calendar, games, more

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .chats: return "Chats"
        case .photos: return "Photos"
        case .calendar: return "Calendar"
        case .games: return "TV & games"
        case .more: return "More"
        }
    }

    public var systemImage: String {
        switch self {
        case .chats: return "bubble.left.and.bubble.right"
        case .photos: return "photo.on.rectangle"
        case .calendar: return "calendar"
        case .games: return "tv"
        case .more: return "ellipsis"
        }
    }
}

/// Where the person is: the tab on screen, and what is open in each.
/// Everything that takes them somewhere goes through here, so it lands
/// in the right tab.
extension AppModel {
    /// A tab goes with its app: the family may have switched one off.
    public var visibleTabs: [AppTab] {
        AppTab.allCases.filter {
            FeatureRegistry.isTabVisible($0, config: familyConfig, isEnrolled: hasEnrolledFamily)
        }
    }

    /// The tab they picked, or the first one left when that one went.
    public var shownTab: AppTab {
        visibleTabs.contains(tab) ? tab : visibleTabs.first ?? .more
    }

    public func path(in tab: AppTab) -> [HouseDestination] { paths[tab] ?? [] }

    /// What the other tabs have open stays open.
    public func show(_ next: AppTab) {
        // A game asks the box for moves every few seconds.
        if next != .games { gameRoom.stopGamePolling() }
        guard next != tab else { return }
        // Adding someone looks for phones nearby while it is open. Two of
        // them, in two tabs, would stop each other.
        paths[shownTab]?.removeAll { $0 == .addSomeone }
        tab = next
    }

    /// Goes to a tab with exactly these screens open in it. When the
    /// family has that tab switched off, they open where the person is.
    public func go(to screens: [HouseDestination], in wanted: AppTab) {
        guard visibleTabs.contains(wanted) else {
            paths[shownTab, default: []] += screens
            return
        }
        paths[wanted] = screens
        show(wanted)
    }

    /// Opens a screen on top of the one that is showing.
    public func push(_ screen: HouseDestination) { paths[shownTab, default: []].append(screen) }

    /// "Message this person", from wherever it was pressed.
    public func openChat(with pubkeyHex: String) { go(to: [.chat(pubkeyHex)], in: .chats) }

    /// Closes the screens that are about something that is gone, with
    /// all that was opened from them, in every tab.
    func closeScreens(where isGone: (HouseDestination) -> Bool) {
        for (tab, path) in paths {
            if let first = path.firstIndex(where: isGone) { paths[tab] = Array(path[..<first]) }
        }
    }

    // MARK: Numbers on the tabs

    /// The number on a tab: how much is new there, or how many things
    /// wait for this person when those are more. What is new goes once
    /// it is seen; what waits goes once it is done.
    public func badge(in tab: AppTab) -> Int {
        switch tab {
        case .chats:
            return chatRows.reduce(0) { $0 + $1.unread }
        case .photos:
            return photoWall.unseenPhotoCount
        case .calendar:
            return max(badge(for: .kitchen), waiting(in: .kitchen))
        case .games:
            return waiting(in: .gameRoom)
        case .more:
            return waiting(in: .frontDoor) + neighborhoodsWaiting
        }
    }

    /// Where a notification leads: the first tab with something new, and
    /// the chat itself when it is the only one. A notification says what
    /// happened in words, not which chat it was in.
    func showWhatIsNew() async {
        let (tabBefore, pathsBefore) = (tab, paths)
        await refreshNews()
        // Whoever went somewhere meanwhile stays there.
        guard tab == tabBefore, paths == pathsBefore,
              let next = visibleTabs.first(where: { badge(in: $0) > 0 }) else { return }
        let unread = next == .chats ? chatRows.filter { $0.unread > 0 } : []
        go(to: unread.count == 1 ? unread.map(\.destination) : [], in: next)
    }
}

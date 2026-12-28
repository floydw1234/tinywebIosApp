import SwiftUI

/// Home of an enrolled phone: the tabs. Each keeps what is open in it
/// while another one is on screen (`Home.swift`).
struct HomeView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        TabView(selection: Binding(get: { model.shownTab }, set: { model.show($0) })) {
            ForEach(model.visibleTabs) { tab in
                NavigationStack(path: Binding(
                    get: { model.path(in: tab) }, set: { model.paths[tab] = $0 })
                ) {
                    TabRoot(model: model, tab: tab)
                        .onAppear(perform: lookForNews)
                        .navigationDestination(for: HouseDestination.self) { screen in
                            RoutedScreen(model: model, screen: screen)
                        }
                }
                .tabItem { Label(tab.title, systemImage: tab.systemImage) }
                .badge(model.badge(in: tab))
                .tag(tab)
            }
        }
        .task {
            if model.users.isEmpty { await model.refreshAll() }
            model.refreshHouseBadges()
        }
    }

    /// Coming to a tab, or back to its first screen.
    private func lookForNews() {
        model.refreshHouseBadges()
        if !model.users.isEmpty { Task { await model.refreshNews() } }
    }
}

/// What a tab shows before anything is opened in it.
struct TabRoot: View {
    @ObservedObject var model: AppModel
    let tab: AppTab

    var body: some View {
        switch tab {
        case .chats: ChatsView(model: model)
        case .photos: PhotoWallFeedView(model: model)
        case .calendar: CalendarView(model: model)
        case .games: GameRoomView(model: model)
        case .more: MoreView(model: model)
        }
    }
}

/// Picks the model a screen belongs to. One opened inside a neighborhood
/// gets that neighborhood's model, the rest the family's, so a screen
/// can only show and write its own dataset.
struct RoutedScreen: View {
    @ObservedObject var model: AppModel
    let screen: HouseDestination

    var body: some View {
        switch screen {
        case .neighborhood(let hoodBase):
            if let hood = model.neighborhoodModel(hoodBaseURLString: hoodBase) {
                NeighborhoodHomeView(model: hood)
            } else {
                neighborhoodUnavailable
            }
        case .inNeighborhood(let hoodBase, let inside):
            if let hood = model.neighborhoodModel(hoodBaseURLString: hoodBase) {
                OpenedScreen(model: hood, screen: inside)
            } else {
                neighborhoodUnavailable
            }
        default:
            OpenedScreen(model: model, screen: screen)
        }
    }

    private var neighborhoodUnavailable: some View {
        ContentUnavailableView(
            "Neighborhood Unavailable", systemImage: "person.3",
            description: Text("This neighborhood is no longer on this phone."))
    }
}

/// One screen, in whichever context its model belongs to. Observes that
/// model, so what is looked up in loaded data (a group, a photo) appears
/// when it loads.
struct OpenedScreen: View {
    @ObservedObject var model: AppModel
    let screen: HouseDestination

    var body: some View {
        switch screen {
        case .chat(let pubkeyHex):
            DirectThreadView(model: model, partnerHex: pubkeyHex)
        case .group(let groupId):
            if let group = model.messages.groups.first(where: { $0.group_id == groupId }) {
                GroupThreadView(model: model, group: group)
            } else {
                ContentUnavailableView(
                    "Group Unavailable", systemImage: "person.3.slash",
                    description: Text("Go back and pull down to load your chats again.")
                )
            }
        case .person(let pubkeyHex):
            PersonView(model: model, pubkeyHex: pubkeyHex)
        case .photo(let blobId):
            PhotoDetailView(model: model, post: model.photoWall.wallPosts.first { $0.blob_id == blobId } ?? NodePhotoPost(blob_id: blobId))
        case .gameMatch(let gameId):
            GameMatchView(model: model, gameIdHex: gameId)
        case .familyMap(let centeredOn):
            FamilyMapView(model: model, centeredOnHex: centeredOn)
        case .addSomeone:
            AddSomeoneView(model: model)
        case .settings:
            SettingsView(model: model, embedded: true)
        case .neighborhoodList:
            NeighborhoodListView(model: model)
        case .photoWall:
            PhotoWallFeedView(model: model)
        case .events:
            EventsView(model: model, embedded: true).marksCalendarSeen(model)
        case .street:
            if let hood = model.hood { StreetView(model: model, hood: hood) }
        case .memberFamilies:
            if let hood = model.hood { MemberFamiliesView(model: model, hood: hood) }
        case .neighborhood, .inNeighborhood:
            // Resolved by `RoutedScreen` before a screen is built.
            EmptyView()
        }
    }
}

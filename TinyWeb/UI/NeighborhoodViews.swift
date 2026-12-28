import SwiftUI

/// The family's neighborhoods: the ones it is in, invites that wait, and
/// starting one.
struct NeighborhoodListView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
                VStack(spacing: 16) {
                    ErrorBanner(model: model)
                    ForEach(model.activeFamilyNeighborhoodMemberships) { membership in
                        NavigationLink(value: HouseDestination.neighborhood(membership.hoodBaseURLString)) {
                            GlassCard { NeighborhoodLabel(model: model, membership: membership) }
                        }
                        .buttonStyle(.plain)
                    }
                    if model.frontDoor.frontDoorInboxViewModel.showsInbox {
                        FrontDoorInboxCard(
                            model: model, viewModel: model.frontDoor.frontDoorInboxViewModel)
                    }
                    if model.houseCan.may(.representFamily), !model.hasNeighborhoodMembership {
                        FoundNeighborhoodCard(model: model)
                    }
                }
                .padding()
            }
        }
        .navigationTitle("Neighborhoods")
        // Again when the box's answer about this person arrives or changes.
        .task(id: model.houseCan) { await model.frontDoor.loadFrontDoor() }
    }
}

/// A neighborhood's first screen, on the neighborhood's own model.
/// Opening and closing it changes nothing at home.
struct NeighborhoodHomeView: View {
    @ObservedObject var model: AppModel
    @State private var showIntercom = false

    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
                VStack(spacing: 16) {
                    ErrorBanner(model: model)
                    if let banner = model.intercom.houseAnnouncementBanner {
                        FamilyAnnouncementBanner(model: model, announcement: banner)
                    }
                    if FeatureRegistry.isLivingRoomVisible(
                        config: model.roomVisibilityConfig, isEnrolled: model.hasEnrolledFamily) {
                        chats
                    }
                    if FeatureRegistry.isPhotoWallVisible(
                        config: model.roomVisibilityConfig, isEnrolled: model.hasEnrolledFamily) {
                        card("Photos", systemImage: "photo.on.rectangle", to: .photoWall,
                             new: model.photoWall.unseenPhotoCount)
                    }
                    if FeatureRegistry.isKitchenVisible(
                        config: model.roomVisibilityConfig, isEnrolled: model.hasEnrolledFamily) {
                        card("Events", systemImage: "calendar", to: .events,
                             waits: model.needsAction(in: .kitchen))
                    }
                    card("Visits", systemImage: "hand.wave", to: .street)
                    // Read-only: who is in the neighborhood. Inviting,
                    // removing and withdrawing have their own screen.
                    if let hood = model.hood {
                        NeighborhoodMemberListCard(hood: hood)
                    }
                    card("Invites and membership", systemImage: "envelope", to: .memberFamilies)
                }
                .padding()
            }
            .refreshable { await model.refreshAll() }
        }
        .navigationTitle(model.neighborhood?.displayLabel ?? "Neighborhood")
        .toolbar {
            if model.intercom.announcementsCan.may(.post) {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        model.intercom.intercomNotice = nil
                        showIntercom = true
                    } label: {
                        Label("Announcement", systemImage: "megaphone.fill")
                    }
                }
            }
        }
        .sheet(isPresented: $showIntercom) {
            IntercomSheet(model: model)
        }
        .task {
            await model.refreshAll()
            model.refreshHouseBadges()
        }
        // Also on the way back from a screen.
        .onAppear { if !model.users.isEmpty { Task { await model.refreshNews() } } }
    }

    /// The neighborhood's chat, and any other group it has.
    @ViewBuilder
    private var chats: some View {
        ForEach(model.chatRows) { row in
            card(row.name, systemImage: "bubble.left.and.bubble.right", to: row.destination, new: row.unread)
        }
        if model.houseLayout.bulletin == nil {
            Text("The neighborhood's box sets up its chat. It will appear here once the box has it ready.")
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private func card(
        _ title: String, systemImage: String, to screen: HouseDestination,
        new: Int = 0, waits: Bool = false
    ) -> some View {
        NavigationLink(value: model.destination(screen)) {
            HStack(spacing: 12) {
                Image(systemName: systemImage).font(.title2)
                Text(title).font(.headline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ActionDot(shown: waits)
                RoomBadge(count: new)
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
            .padding()
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
        }
        .buttonStyle(.plain)
    }
}

/// Which families are in a neighborhood: inviting, removing and
/// withdrawing.
struct MemberFamiliesView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var hood: NeighborhoodModel

    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
                VStack(spacing: 16) {
                    ErrorBanner(model: model)
                    NeighborhoodMembersCard(hood: hood)
                }
                .padding()
            }
        }
        .navigationTitle("Membership")
    }
}

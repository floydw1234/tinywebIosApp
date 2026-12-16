import SwiftUI

/// Pick a neighborhood when the family belongs to more than one.
struct NeighborhoodListView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ZStack {
            AppBackground()
            List(model.activeFamilyNeighborhoodMemberships) { membership in
                NavigationLink(value: HouseDestination.neighborhood(membership.hoodBaseURLString)) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(membership.displayLabel).font(.headline)
                        Text(membership.hoodBaseURLString)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .scrollContentBackground(.hidden)
        }
        .navigationTitle("Neighborhoods")
    }
}

/// Neighborhood rooms while the active family stays the home record.
struct NeighborhoodHomeView: View {
    @ObservedObject var model: AppModel
    let hoodBaseURL: String
    @State private var showIntercom = false

    private var membership: NeighborhoodMembership? {
        model.neighborhoodMembership(hoodBaseURLString: hoodBaseURL)
    }

    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
                VStack(spacing: 16) {
                    ErrorBanner(model: model)
                    if let banner = model.houseAnnouncementBanner {
                        AnnouncementBanner(
                            announcement: banner,
                            authorName: model.userName(forPubkeyHex: banner.member_pubkey),
                            onDismiss: { model.dismissHouseAnnouncement(banner) }
                        )
                    }
                    if FeatureRegistry.isLivingRoomVisible(
                        config: model.familyConfig, isEnrolled: model.hasEnrolledFamily) {
                        neighborhoodRoomCard(
                            destination: .livingRoom, room: .livingRoom,
                            title: "Bulletin Board", systemImage: "pin",
                            subtitle: "Shared with the whole neighborhood")
                    }
                    if FeatureRegistry.isKitchenVisible(
                        config: model.familyConfig, isEnrolled: model.hasEnrolledFamily) {
                        neighborhoodRoomCard(
                            destination: .kitchen, room: .kitchen,
                            title: "Events", systemImage: "calendar",
                            subtitle: "Neighborhood calendar")
                    }
                    neighborhoodRoomCard(
                        destination: .street, room: .frontDoor,
                        title: "Street", systemImage: "house.and.flag",
                        subtitle: "Step out — every family a house")
                    if NeighborhoodPolicy.showsMembershipOnHome(isClan: true)
                        || NeighborhoodPolicy.showsMembershipAtFrontDoor(isClan: true) {
                        NeighborhoodMembersCard(model: model)
                    }
                    HStack(spacing: 12) {
                        neighborhoodRoomCard(
                            destination: .frontDoor, room: .frontDoor,
                            title: "Front Door", systemImage: "door.left.hand.open",
                            subtitle: "Invites and membership")
                    }
                }
                .padding()
            }
            .refreshable { await model.refreshAll() }
        }
        .navigationTitle(membership?.displayLabel ?? "Neighborhood")
        .toolbar {
            if model.canPostAnnouncement {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        model.intercomNotice = nil
                        showIntercom = true
                    } label: {
                        Label("Intercom", systemImage: "megaphone.fill")
                    }
                }
            }
        }
        .sheet(isPresented: $showIntercom) {
            IntercomSheet(model: model)
        }
        .task {
            if let membership, !model.isInNeighborhoodView {
                await model.enterNeighborhood(membership)
            } else if model.users.isEmpty {
                await model.refreshAll()
            }
            model.refreshHouseBadges()
        }
        .onDisappear { Task { await model.leaveNeighborhoodViewAndReloadHome() } }
    }

    private func neighborhoodRoomCard(
        destination: HouseDestination, room: HouseRoomID,
        title: String, systemImage: String, subtitle: String
    ) -> some View {
        NavigationLink(value: destination) {
            HStack(spacing: 12) {
                Image(systemName: systemImage).font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
            .padding()
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
        }
        .buttonStyle(.plain)
        .onAppear { model.enterHouseRoom(room) }
    }
}
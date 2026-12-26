import SwiftUI

/// Pick a neighborhood when the family belongs to more than one.
struct NeighborhoodListView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ZStack {
            AppBackground()
            List(model.activeFamilyNeighborhoodMemberships) { membership in
                NavigationLink(value: HouseDestination.neighborhood(membership.hoodBaseURLString)) {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(membership.displayLabel).font(.headline)
                            Text(membership.hoodBaseURLString)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let hood = model.neighborhoodModel(hoodBaseURLString: membership.hoodBaseURLString) {
                            NeighborhoodActionDot(model: hood)
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
        }
        .navigationTitle("Neighborhoods")
    }
}

/// Neighborhood rooms, on the neighborhood's own model. Opening and
/// closing this screen changes nothing at home.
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
                        AnnouncementBanner(
                            announcement: banner,
                            authorName: model.userName(forPubkeyHex: banner.member_pubkey),
                            onDismiss: { model.intercom.dismissHouseAnnouncement(banner) }
                        )
                    }
                    if FeatureRegistry.isLivingRoomVisible(
                        config: model.roomVisibilityConfig, isEnrolled: model.hasEnrolledFamily) {
                        neighborhoodRoomCard(
                            destination: .livingRoom,
                            title: "Bulletin Board", systemImage: "pin",
                            subtitle: "Shared with the whole neighborhood")
                    }
                    if FeatureRegistry.isKitchenVisible(
                        config: model.roomVisibilityConfig, isEnrolled: model.hasEnrolledFamily) {
                        neighborhoodRoomCard(
                            destination: .kitchen, needsAction: model.needsAction(in: .kitchen),
                            title: "Events", systemImage: "calendar",
                            subtitle: "Neighborhood calendar")
                    }
                    neighborhoodRoomCard(
                        destination: .street,
                        title: "Street", systemImage: "house.and.flag",
                        subtitle: "Step out — every family a house")
                    // Read-only: who is in the neighborhood.
                    // Management (invite, remove, withdraw,
                    // dissolve) lives at the Front Door, below.
                    if let hood = model.hood {
                        NeighborhoodMemberListCard(hood: hood)
                    }
                    HStack(spacing: 12) {
                        neighborhoodRoomCard(
                            destination: .frontDoor,
                            title: "Front Door", systemImage: "door.left.hand.open",
                            subtitle: "Invites and membership")
                    }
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
                        Label("Intercom", systemImage: "megaphone.fill")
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
    }

    private func neighborhoodRoomCard(
        destination: HouseDestination, needsAction: Bool = false,
        title: String, systemImage: String, subtitle: String
    ) -> some View {
        NavigationLink(value: model.destination(destination)) {
            HStack(spacing: 12) {
                Image(systemName: systemImage).font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                ActionDot(shown: needsAction)
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
            .padding()
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
        }
        .buttonStyle(.plain)
    }
}
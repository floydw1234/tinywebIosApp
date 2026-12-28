import SwiftUI

/// Chats: the family chat, the other groups and every person, one
/// full-width row each.
struct ChatsView: View {
    @ObservedObject var model: AppModel
    @State private var showNewGroup = false

    var body: some View {
        ZStack {
            AppBackground()
            VStack(spacing: 0) {
                ErrorBanner(model: model)
                list
            }
        }
        .navigationTitle(AppTab.chats.title)
        .toolbar {
            if !model.houseLayout.bedrooms.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button { showNewGroup = true } label: {
                        Label("New group", systemImage: "person.3.badge.plus")
                    }
                }
            }
        }
        .sheet(isPresented: $showNewGroup) { NewGroupSheet(model: model) }
    }

    private var list: some View {
        List {
            if let banner = model.intercom.houseAnnouncementBanner {
                FamilyAnnouncementBanner(model: model, announcement: banner)
                    .listRowBackground(Color.clear)
            }
            if let helperCaption = model.helperMembershipCaption {
                Text(helperCaption)
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            ForEach(model.chatRows) { row in
                NavigationLink(value: row.destination) {
                    HStack {
                        Text(row.name).font(.headline)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        RoomBadge(count: row.unread)
                    }
                }
            }
            if !model.isLoading, model.houseLayout.bulletin == nil {
                Text("Your family box sets up the family chat. It will appear here once the box has it ready.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            NavigationLink(value: HouseDestination.addSomeone) {
                Label("Add someone", systemImage: "plus")
            }
        }
        .scrollContentBackground(.hidden)
        .refreshable { await model.refreshAll() }
    }
}

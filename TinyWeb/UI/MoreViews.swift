import SwiftUI

/// More: everything that is not a tab of its own.
struct MoreView: View {
    @ObservedObject var model: AppModel
    @State private var showAnnouncement = false

    var body: some View {
        ZStack {
            AppBackground()
            VStack(spacing: 0) {
                ErrorBanner(model: model)
                list
            }
        }
        .navigationTitle(AppTab.more.title)
        .sheet(isPresented: $showAnnouncement) { IntercomSheet(model: model) }
    }

    private var list: some View {
        List {
            // It stands on top of Chats, unless the family has that off.
            if !model.visibleTabs.contains(.chats), let banner = model.intercom.houseAnnouncementBanner {
                FamilyAnnouncementBanner(model: model, announcement: banner)
                    .listRowBackground(Color.clear)
            }
            if model.switcherFamilies.count > 1 {
                Section("Your families") {
                    ForEach(model.switcherFamilies) { family in familyRow(family) }
                }
            }
            Section {
                row("Add someone", systemImage: "person.badge.plus", to: .addSomeone,
                    waits: model.lettingIn.pendingJoiner != nil)
                if FeatureRegistry.isFamilyMapVisible(
                    config: model.familyConfig, isEnrolled: model.hasEnrolledFamily) {
                    row("Map", systemImage: "map", to: .familyMap(centeredOn: nil))
                }
                if model.intercom.announcementsCan.may(.post) {
                    Button {
                        model.intercom.intercomNotice = nil
                        showAnnouncement = true
                    } label: {
                        MoreLabel(title: "Announcement", systemImage: "megaphone")
                    }
                    .foregroundStyle(.primary)
                }
            }
            if model.hasNeighborhoodMembership || model.frontDoor.frontDoorInboxViewModel.needsAnswer {
                Section("Neighbors") {
                    ForEach(model.activeFamilyNeighborhoodMemberships) { membership in
                        NavigationLink(value: HouseDestination.neighborhood(membership.hoodBaseURLString)) {
                            NeighborhoodLabel(model: model, membership: membership)
                        }
                    }
                    if model.frontDoor.frontDoorInboxViewModel.needsAnswer {
                        row("Neighborhood invites", systemImage: "envelope", to: .neighborhoodList, waits: true)
                    }
                }
            }
            Section {
                row("Settings", systemImage: "gearshape", to: .settings)
            }
        }
        .scrollContentBackground(.hidden)
        .refreshable { await model.refreshAll() }
    }

    private func row(
        _ title: String, systemImage: String, to screen: HouseDestination, waits: Bool = false
    ) -> some View {
        NavigationLink(value: screen) {
            HStack {
                MoreLabel(title: title, systemImage: systemImage)
                Spacer()
                ActionDot(shown: waits)
            }
        }
    }

    private func familyRow(_ family: FamilyRecord) -> some View {
        Button {
            Task { await model.switchFamily(id: family.id) }
        } label: {
            WordsRow {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.householdDisplayName(for: family))
                    if let caption = family.membershipCaption {
                        Text(caption).font(.caption).foregroundStyle(.secondary)
                    }
                }
                FamilyNewsDot(shown: model.hasNews(familyId: family.id))
                if family.id == model.activeFamilyId {
                    Image(systemName: "checkmark").accessibilityLabel("On screen now")
                }
            }
        }
        .foregroundStyle(.primary)
        .disabled(family.id == model.activeFamilyId)
    }
}

/// A row's symbol and words. At large text the words stand under the
/// symbol, and a word too long for the row gets smaller, never split.
private struct MoreLabel: View {
    let title: String
    let systemImage: String
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: systemImage).foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text(title)
                    .lineLimit(title.split(separator: " ").count)
                    .minimumScaleFactor(0.6)
            }
        } else {
            Label(title, systemImage: systemImage)
        }
    }
}

/// A neighborhood's name, with a dot when something there waits for this
/// person.
struct NeighborhoodLabel: View {
    @ObservedObject var model: AppModel
    let membership: NeighborhoodMembership

    var body: some View {
        HStack {
            Label(membership.displayLabel, systemImage: "person.3")
            Spacer()
            if let hood = model.neighborhoodModel(hoodBaseURLString: membership.hoodBaseURLString) {
                NeighborhoodActionDot(model: hood)
            }
        }
    }
}

/// The family's announcement, where people look first.
struct FamilyAnnouncementBanner: View {
    @ObservedObject var model: AppModel
    let announcement: NodeAnnouncement

    var body: some View {
        AnnouncementBanner(
            announcement: announcement,
            authorName: model.userName(forPubkeyHex: announcement.member_pubkey),
            onDismiss: { model.intercom.dismissHouseAnnouncement(announcement) })
    }
}

/// Letting someone into the family, next to you or from afar. Joining
/// another family is in Settings.
struct AddSomeoneView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
                VStack(spacing: 16) {
                    ErrorBanner(model: model)
                    ApproveJoinCard(model: model)
                    if model.remoteInvites.remoteAddCan.may(.invite) {
                        RemoteInviteFounderCard(model: model)
                    }
                }
                .padding()
            }
        }
        .navigationTitle("Add someone")
        // The large title is one line and would be cut at the largest text.
        .navigationBarTitleDisplayMode(typeSize.isAccessibilitySize ? .inline : .automatic)
        // Again when the box's answer about this person arrives or changes.
        .task(id: model.houseCan) { await model.frontDoor.loadFrontDoor() }
    }
}

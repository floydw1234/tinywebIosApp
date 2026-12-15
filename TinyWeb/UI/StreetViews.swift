import SwiftUI

/// The Street: stepping out of the neighborhood's front door.
/// Every member family is a house; tapping a house opens that
/// family's home in the neighborhood. Liquid Glass, rooms
/// metaphor, no new tabs — same language as HouseViews.
struct StreetView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ErrorBanner(model: model)
                    if let err = model.neighborhoodMembersError {
                        Text(err).font(.footnote).foregroundStyle(.red)
                    }
                    if model.streetHouses.isEmpty {
                        Text("No houses on this street yet. When another family joins the neighborhood, their house will appear here.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    } else {
                        ForEach(model.streetHouses) { house in
                            streetHouseCard(house)
                        }
                    }
                }
                .padding()
            }
            .refreshable { await model.loadNeighborhoodMembers() }
        }
        .navigationTitle(model.neighborhoodName ?? "Street")
        .task { await model.loadNeighborhoodMembers() }
    }

    private func streetHouseCard(_ house: StreetHouse) -> some View {
        NavigationLink(value: HouseDestination.streetHouse(house.householdFounderPubkey)) {
            HStack(spacing: 12) {
                Image(systemName: "house.fill").font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(house.householdName).font(.headline)
                    HStack(spacing: 6) {
                        if house.isFounding {
                            Text("Founding family").font(.caption).foregroundStyle(.secondary)
                        }
                        if house.isYours {
                            Text("Your house").font(.caption).bold()
                        }
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            house.isYours ? "\(house.householdName), your house" : house.householdName)
    }
}

/// One family's home in the neighborhood: its shared presence only.
/// The entry points open the existing neighborhood spaces (porch /
/// bulletin, community board / photo wall, block-party board /
/// events), which are shared by the whole street — this view does
/// not show that family's private household data, and says so.
struct StreetHouseView: View {
    @ObservedObject var model: AppModel
    let founderPubkey: String

    private var house: StreetHouse? {
        StreetViewModel.house(forFounderPubkey: founderPubkey, in: model.streetHouses)
    }

    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let house {
                        header(house)
                        ForEach(StreetEntryPoint.allCases, id: \.self) { entry in
                            entryCard(entry)
                        }
                        Text("These are the neighborhood's shared spaces, shown from this family's front door. Their private household rooms stay at their home.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        ContentUnavailableView(
                            "House Unavailable", systemImage: "house.slash",
                            description: Text("This family is no longer on this street. Pull to refresh on the Street."))
                    }
                }
                .padding()
            }
        }
        .navigationTitle(house?.householdName ?? "House")
        .task { await model.loadNeighborhoodMembers() }
    }

    private func header(_ house: StreetHouse) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "house.fill").font(.title2)
                Text(house.householdName).font(.title3).bold()
            }
            if house.isFounding {
                Text("Founding family").font(.subheadline).foregroundStyle(.secondary)
            }
            if house.isYours {
                Text("Your house").font(.subheadline).bold()
            }
        }
    }

    private func entryCard(_ entry: StreetEntryPoint) -> some View {
        NavigationLink(value: entry.destination) {
            HStack(spacing: 12) {
                Image(systemName: entry.systemImage).font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.title).font(.headline)
                    Text(entry.subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24))
        }
        .buttonStyle(.plain)
    }
}

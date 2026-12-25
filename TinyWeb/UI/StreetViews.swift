import SwiftUI

/// The Street: stepping out of the neighborhood's front door.
/// Every member family is a house; knocking on a house visits it.
/// Houses present knock/visit only — no per-house photos or chat.
/// Liquid Glass, rooms metaphor, no new tabs — same language as
/// HouseViews.
struct StreetView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var hood: NeighborhoodModel

    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ErrorBanner(model: model)
                    if let err = hood.neighborhoodMembersError {
                        Text(err).font(.footnote).foregroundStyle(.red)
                    }
                    if let notice = hood.streetVisitNotice {
                        Text(notice).font(.footnote).foregroundStyle(.tint)
                    }
                    if !hood.hostPendingVisits.isEmpty {
                        Text("Knocks at your door").font(.headline)
                        ForEach(hood.hostPendingVisits) { visit in
                            hostPendingCard(visit)
                        }
                    }
                    if hood.streetHouses.isEmpty {
                        Text("No houses on this street yet. When another family joins the neighborhood, their house will appear here.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    } else {
                        ForEach(hood.streetHouses) { house in
                            streetHouseCard(house)
                        }
                    }
                }
                .padding()
            }
            .refreshable { await hood.loadNeighborhoodMembers() }
        }
        .navigationTitle(hood.neighborhoodName ?? "Street")
        .task { await hood.loadNeighborhoodMembers() }
    }

    private func hostPendingCard(_ visit: NeighborhoodGuestVisit) -> some View {
        let guestName = hood.streetHouses.first {
            $0.householdFounderPubkey == visit.visitor_household_founder_pubkey
        }?.householdName ?? FamilyLabel.unknown
        return VStack(alignment: .leading, spacing: 8) {
            Text(guestName).font(.headline)
            Text("Waiting for you to let them in.")
                .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Button("Admit") {
                    Task { await hood.admitHostVisit(visit) }
                }
                .disabled(hood.streetVisitBusy)
                Button("Decline", role: .cancel) {
                    Task { await hood.denyHostVisit(visit) }
                }
                .disabled(hood.streetVisitBusy)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24))
    }

    @ViewBuilder
    private func streetHouseCard(_ house: StreetHouse) -> some View {
        // Your own house shows on the Street marked as yours,
        // but it is not a visitable porch entry.
        if house.isVisitable {
            NavigationLink(value: model.destination(.streetHouse(house.householdFounderPubkey))) {
                houseCardContent(house, visitable: true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(house.householdName)
        } else {
            houseCardContent(house, visitable: false)
                .accessibilityLabel("\(house.householdName), your house")
        }
    }

    private func houseCardContent(_ house: StreetHouse, visitable: Bool) -> some View {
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
            if visitable {
                Text("Knock").font(.caption).foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24))
    }
}

/// One family's house on a visit: knock/visit only. Houses carry
/// no separate photos or chat — the Bulletin Board is the one
/// shared chat place for the whole street, and this view does not
/// show that family's private household data.
struct StreetHouseView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var hood: NeighborhoodModel
    let founderPubkey: String

    private var house: StreetHouse? {
        StreetViewModel.house(forFounderPubkey: founderPubkey, in: hood.streetHouses)
    }

    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let house, house.isVisitable {
                        header(house)
                        if let err = hood.streetVisitError {
                            Text(err).font(.footnote).foregroundStyle(.red)
                        }
                        if hood.streetVisitBusy {
                            Text("Knocking…").font(.subheadline).foregroundStyle(.secondary)
                        }
                        Text(visitBodyText(for: house))
                            .font(.subheadline).foregroundStyle(.secondary)
                        NavigationLink(value: model.destination(.livingRoom)) {
                            HStack(spacing: 12) {
                                Image(systemName: "pin").font(.title2)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Bulletin Board").font(.headline)
                                    Text("The whole neighborhood's shared board")
                                        .font(.caption).foregroundStyle(.secondary)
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
                    } else if let house {
                        header(house)
                        Text("This is your house. It is not a place you visit from the Street.")
                            .font(.subheadline).foregroundStyle(.secondary)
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
        .task {
            await hood.loadNeighborhoodMembers()
            await hood.beginStreetHouseVisit(hostHouseholdFounderHex: founderPubkey)
        }
    }

    private func visitBodyText(for house: StreetHouse) -> String {
        // Not everyone on a visit may post on the board, so this only says what it is.
        let bulletin =
            "The whole street shares one Bulletin Board, and this house has no separate chat or photos."
        switch hood.streetVisit?.status {
        case "pending":
            return "Knock sent — waiting for the host family to let you in. \(bulletin)"
        case "active":
            return "You knocked and are visiting the \(house.householdName) house. \(bulletin)"
        default:
            return "You knocked and are visiting the \(house.householdName) house. \(bulletin)"
        }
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
}
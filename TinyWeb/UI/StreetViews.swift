import SwiftUI

/// The Street: stepping out of the neighborhood's front door.
/// Every member family is a house. Visiting one comes later: until
/// then each house has a button that only says so, and nothing here
/// knocks. The one shared Bulletin Board, with its Photo Wall, is on
/// the neighborhood's page.
/// Liquid Glass, rooms metaphor, no new tabs — same language as
/// HouseViews.
struct StreetView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var hood: NeighborhoodModel
    @State private var showVisitsLater = false

    static let visitsLater = "Short home visits available soon"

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
        .alert(Self.visitsLater, isPresented: $showVisitsLater) {
            Button("OK", role: .cancel) {}
        }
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

    private func streetHouseCard(_ house: StreetHouse) -> some View {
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
            if house.isVisitable {
                // Looks off but still answers a tap, to say why.
                Button("Visit") { showVisitsLater = true }
                    .buttonStyle(.bordered)
                    .tint(.gray)
                    .opacity(0.5)
                    .accessibilityLabel("Visit \(house.householdName)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24))
    }
}

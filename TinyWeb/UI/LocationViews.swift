import CoreLocation
import MapKit
import SwiftUI

/// Settings: what this phone shares with the family on screen.
/// Opt-in per family, on this device only — Off / While using the app /
/// Always, plus precise or approximate. Plain family wording;
/// sharing is for coordinating, never described as safety.
struct LocationSharingSection: View {
    @ObservedObject var model: AppModel

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Location sharing").font(.title3).bold()
                Text("Share where you are with this family so you can see each other on the family map in the kitchen. You choose here, on your phone, for each family separately — no one else can turn this on for you.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Picker("Share my location", selection: modeBinding) {
                    ForEach(LocationSharingMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                Toggle("Precise location", isOn: preciseBinding)
                    .disabled(model.location.locationPreferences.mode == .off)
                Text(model.location.locationPreferences.precise
                     ? "Your family sees the place this phone reports."
                     : "Your family sees roughly the neighborhood — your location is rounded to about a kilometer on this phone before it is shared.")
                    .font(.caption).foregroundStyle(.secondary)
                if model.locationPublisher.isDenied, model.location.locationPreferences.mode != .off {
                    Label("Location is off because this phone hasn't allowed TinyWeb to use it. You can allow it in Settings — Privacy & Security — Location Services.", systemImage: "location.slash")
                        .font(.caption).foregroundStyle(.secondary)
                } else if model.location.locationPreferences.mode != .off {
                    Text("Updates use the phone's built-in movement alerts, so this uses almost no battery.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var modeBinding: Binding<LocationSharingMode> {
        Binding(
            get: { model.location.locationPreferences.mode },
            set: { newMode in
                Task { await model.location.setLocationSharing(mode: newMode, precise: model.location.locationPreferences.precise) }
            }
        )
    }

    private var preciseBinding: Binding<Bool> {
        Binding(
            get: { model.location.locationPreferences.precise },
            set: { newValue in
                Task { await model.location.setLocationSharing(mode: model.location.locationPreferences.mode, precise: newValue) }
            }
        )
    }
}

/// Bedroom: the room person's location card, shown only when
/// they are sharing. Where they are (a place name resolved on
/// THIS phone, else the coordinates) plus how fresh it is.
/// Tapping opens the shared family map centered on them.
struct BedroomLocationCard: View {
    @ObservedObject var model: AppModel
    let partnerHex: String
    @State private var placeLabel: String?

    private var location: NodeLocation? {
        Locations.location(forMemberHex: partnerHex, in: model.location.locations)
    }

    var body: some View {
        // Gated with the kitchen map card on `location`: this card
        // is the family map's other entry point from the House, so
        // leaving it would keep the map reachable when the family
        // has location off.
        if let location, FeatureRegistry.isFamilyMapVisible(
            config: model.familyConfig, isEnrolled: model.hasEnrolledFamily) {
            NavigationLink(value: HouseDestination.familyMap(centeredOn: partnerHex)) {
                HStack(spacing: 12) {
                    Image(systemName: "mappin.and.ellipse").font(.title3)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(placeLabel ?? Locations.coordinateText(latitude: location.latitude, longitude: location.longitude))
                            .font(.subheadline).bold()
                            .lineLimit(1)
                        Text(Locations.freshnessText(updatedAt: location.updated_at))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
            }
            .buttonStyle(.plain)
            .padding(.horizontal)
            .padding(.top, 6)
            .task(id: location.updated_at) { await resolvePlace(for: location) }
        }
    }

    /// Reverse-geocodes on this phone only; the box stores
    /// coordinates and never sees the place name lookup.
    private func resolvePlace(for location: NodeLocation) async {
        let fix = CLLocation(latitude: location.latitude, longitude: location.longitude)
        let placemarks = try? await CLGeocoder().reverseGeocodeLocation(fix)
        guard let placemark = placemarks?.first else { return }
        let parts = [placemark.name, placemark.locality].compactMap { $0 }.filter { !$0.isEmpty }
        let unique = parts.enumerated().filter { index, part in
            index == 0 || part != parts[index - 1]
        }.map(\.element)
        if !unique.isEmpty {
            placeLabel = unique.joined(separator: ", ")
        }
    }
}

/// Kitchen: the one shared family map card. Opens the full map
/// with a pin for every sharing member.
struct KitchenFamilyMapCard: View {
    @ObservedObject var model: AppModel

    var body: some View {
        NavigationLink(value: HouseDestination.familyMap(centeredOn: nil)) {
            HStack(spacing: 12) {
                Image(systemName: "map").font(.title3)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Family map").font(.subheadline).bold()
                    Text(model.location.locations.isEmpty
                         ? "No one is sharing a location right now."
                         : "\(model.location.locations.count) sharing now")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
        }
        .buttonStyle(.plain)
        .padding(.horizontal)
        .padding(.top, 10)
    }
}

/// The shared family map: one pin per sharing member (name +
/// freshness). Tapping a pin shows who it is; the button there
/// leads back to that person's room. Opened centered on one
/// person from their bedroom card, or fitting everyone from
/// the kitchen.
struct FamilyMapView: View {
    @ObservedObject var model: AppModel
    let centeredOnHex: String?
    @State private var position: MapCameraPosition = .automatic
    @State private var selectedHex: String?

    private var pins: [FamilyMapPin] {
        Locations.pins(locations: model.location.locations, users: model.users)
    }

    private var selectedPin: FamilyMapPin? {
        pins.first { $0.memberHex == selectedHex }
    }

    var body: some View {
        Group {
            if pins.isEmpty {
                ContentUnavailableView(
                    "No One Is Sharing", systemImage: "map.slash",
                    description: Text("When someone in your family shares their location, they will appear here.")
                )
            } else {
                map
            }
        }
        .background(AppBackground())
        .navigationTitle("Family Map")
        .task { await model.location.loadLocations() }
        .onAppear { centerInitially() }
    }

    private var map: some View {
        Map(position: $position, selection: $selectedHex) {
            ForEach(pins) { pin in
                Marker(
                    pin.name,
                    coordinate: CLLocationCoordinate2D(latitude: pin.latitude, longitude: pin.longitude)
                )
                .tag(pin.memberHex)
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let selectedPin {
                selectedCard(selectedPin)
            }
        }
    }

    private func selectedCard(_ pin: FamilyMapPin) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(pin.name).font(.subheadline).bold()
                Text(Locations.freshnessText(updatedAt: pin.updatedAt))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            // Hidden with the bedrooms: the map must not become a
            // back door into a bedroom the family config turned off;
            // your own pin never offers your own room.
            if pin.memberHex != model.myPubkeyHex,
               FeatureRegistry.isBedroomsVisible(
                config: model.familyConfig, isEnrolled: model.hasEnrolledFamily) {
                Button {
                    model.housePath.append(.bedroom(pin.memberHex))
                } label: {
                    Label("Room", systemImage: "door.left.hand.open")
                }
                .buttonStyle(.glassProminent)
            }
        }
        .padding(14)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    private func centerInitially() {
        if let centeredOnHex {
            selectedHex = centeredOnHex
            if let pin = pins.first(where: { $0.memberHex == centeredOnHex }) {
                position = .region(MKCoordinateRegion(
                    center: CLLocationCoordinate2D(latitude: pin.latitude, longitude: pin.longitude),
                    span: MKCoordinateSpan(latitudeDelta: 0.05, longitudeDelta: 0.05)
                ))
                return
            }
        }
        position = .automatic
    }
}

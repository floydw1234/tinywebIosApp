import Combine
import Foundation

/// What location sharing needs from the family it belongs to.
@MainActor
protocol LocationHost: FeatureHost {
    var storeFatalMessage: String? { get }
    var phone: PhoneModel? { get }
}

extension AppModel: LocationHost {}

/// Location sharing with one family (per-device opt-in; current
/// location only): who is sharing, and what this phone shares.
@MainActor
public final class LocationModel: ObservableObject, FeatureModel {
    weak var host: (any LocationHost)?
    var featureHost: (any FeatureHost)? { host }
    private var storeFatalMessage: String? { host?.storeFatalMessage }

    private let locationSharingStore: LocationSharingStore
    private let locationPublisher: LocationPublisher
    /// Latest fetched locations: only members currently sharing.
    @Published public private(set) var locations: [NodeLocation] = []
    /// What this phone shares with THIS family (mode +
    /// precise/approximate).
    @Published public private(set) var locationPreferences: LocationSharingPreferences

    init(store: LocationSharingStore, publisher: LocationPublisher, familyId: String?) {
        locationSharingStore = store
        locationPublisher = publisher
        locationPreferences = store.load(familyId: familyId)
    }

    /// The store has settled which family this is.
    func settled(familyId: String?) {
        locationPreferences = locationSharingStore.load(familyId: familyId)
    }

    /// The fetched location for one member, if they are sharing.
    public func location(forMemberHex memberHex: String) -> NodeLocation? {
        Locations.location(forMemberHex: memberHex, in: locations)
    }

    /// Fetches `GET /locations`. Only sharing members come back;
    /// a failure warns instead of blocking the House.
    public func loadLocations() async {
        guard !isClanFamily else { return } // house-only route
        guard let client = signedClient else { return }
        do {
            locations = try await client.getLocations()
        } catch {
            host?.couldNotLoad(error, "Locations", warning: "Could not load locations.") { [weak self] in
                await self?.loadLocations()
            }
        }
    }

    /// One significant-change fix: sign + submit a record
    /// (approximate rounding happens before signing when the
    /// person chose approximate).
    public func publishCurrentLocation(latitude: Double, longitude: Double, accuracy: Double) async {
        guard storeFatalMessage == nil else { return }
        guard locationPreferences.mode.isOn, !locationPublisher.isDenied else { return }
        guard let client = signedClient else { return }
        do {
            let identity = try activeIdentity()
            let bytes = try Locations.buildLocationEnvelope(
                latitude: latitude, longitude: longitude, accuracy: accuracy,
                precise: locationPreferences.precise, identity: identity
            )
            try await client.submitLocation(bytes)
            await loadLocations()
        } catch {
            // Nobody waits for this one: the next place is sent as the
            // phone moves on.
            host?.couldNotLoad(error, "Location", warning: "Could not share your location.", again: nil)
        }
    }

    /// Best-effort tombstone: a failed publish is a warning,
    /// never a blocker for turning sharing off on this phone.
    public func publishLocationTombstone() async {
        guard storeFatalMessage == nil else { return }
        await request(failing: {
            host?.warningMessage = "Could not tell the family box to forget your location. \(FriendlyError.message(for: $0)) It will stop being shared when it goes stale."
        }) { client in
            let identity = try activeIdentity()
            let bytes = try Locations.buildTombstoneEnvelope(identity: identity)
            try await client.submitLocation(bytes)
            locations.removeAll { $0.member_pubkey == identity.memberPubkeyHex }
        }
    }

    /// Saves a new sharing choice for this family, from Settings.
    /// Switching to Off publishes the tombstone to this family once
    /// (best effort); other families' choices are untouched. The
    /// phone then runs GPS for whoever is still shared with.
    public func setLocationSharing(mode: LocationSharingMode, precise: Bool) async {
        guard !isClanFamily, let familyId = activeFamilyId else { return }
        let preferences = LocationSharingPreferences(mode: mode, precise: precise)
        locationPreferences = preferences
        locationSharingStore.save(preferences, familyId: familyId)
        host?.phone?.applyLocationSharing(wantsFreshFix: mode.isOn)
        if !mode.isOn { await publishLocationTombstone() }
    }
}

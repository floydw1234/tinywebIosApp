import Combine
import Foundation

/// The family's address: where phones find its box, and the founder's way
/// to move it.
@MainActor
public final class BoxAddressModel: ObservableObject, FeatureModel {
    weak var host: (any FeatureHost)?
    var featureHost: (any FeatureHost)? { host }

    /// What the box says of itself; nil on a box too old to say.
    @Published public private(set) var places: BoxPlaces?
    /// The address doesn't reach the box now; the home Wi-Fi does.
    @Published public private(set) var isOnHomeNetwork = false
    @Published public private(set) var isBusy = false
    /// Plain words about the last change.
    @Published public private(set) var message: String?

    public func load() async {
        guard myPubkeyHex != nil else { return }
        // Not being able to say where the box is, is nothing to report here.
        await request(failing: { _ in }) { client in
            var said = client.boxPlaces
            if said == nil { said = try await client.fetchBoxPlaces() }
            places = said
            isOnHomeNetwork = client.isOnHomeNetwork
        }
    }

    /// The founder's change. This phone moves with it, the others when they
    /// next open the app.
    public func change(to typed: String) async {
        guard !isBusy else { return }
        isBusy = true
        message = nil
        defer { isBusy = false }
        await request(failing: { message = FriendlyError.message(for: $0) }) { client in
            places = try await client.changeBoxAddress(to: typed)
            message = "Saved. Your family's phones move over by themselves when they next open TinyWeb."
        }
    }
}

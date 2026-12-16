import Foundation
import SwiftUI

/// Host-provided services handed to every feature module.
/// Features must go through this, never globals.
public struct FeatureHostServices {
    public let model: AppModel

    public init(model: AppModel) { self.model = model }

    /// Enrollment state machine for the ACTIVE family, via the
    /// model's guarded accessor (Keychain-backed in the app):
    /// never a previous family's manager in-session.
    @MainActor public var enrollmentManager: EnrollmentManager { model.currentEnrollmentManager() }
    /// Signed client when enrolled, else nil. Resolved through
    /// the model's guarded accessor so it always carries the
    /// active family's keys at the active family's box.
    @MainActor public var client: TinyWebClient? {
        guard model.signedClient != nil else { return nil }
        return try? model.activeSignedClient()
    }
    /// Group ratchet/share manager.
    @MainActor public var groupSessions: GroupSessionManager { model.groupSessions }
    /// Latest family configuration (unrestricted on failure).
    @MainActor public var familyConfig: FamilyConfig { model.familyConfig }

    @MainActor public func showError(_ message: String) { model.showError(message) }
    public func refreshAll() async { await model.refreshAll() }
}

/// One baked-in feature ("App") module descriptor. No downloaded
/// code: features ship in the binary and are shown/hidden by the
/// server-driven family configuration.
public struct TinyWebFeature {
    public let id: String
    public let title: String
    public let systemImage: String
    public let makeRoot: (FeatureHostServices) -> AnyView

    public init(
        id: String, title: String, systemImage: String,
        makeRoot: @escaping (FeatureHostServices) -> AnyView
    ) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
        self.makeRoot = makeRoot
    }

    @ViewBuilder
    public func rootView(services: FeatureHostServices) -> some View {
        makeRoot(services)
    }
}

/// Ordered baked-in features and their visibility rules.
/// Joining is a gate, not a tab: `joinId` is kept only so a
/// server config that still lists "join" is understood and
/// ignored, never rendered as a tab.
public enum FeatureRegistry {
    public static let joinId = "join"
    public static let peopleId = "people"
    public static let chatId = "chat"
    public static let eventsId = "events"
    public static let settingsId = "settings"
    /// Box app ids with no baked-in feature of their own. They gate
    /// sections inside House rooms instead (see the House helpers
    /// below); `filesId` gates nothing today, as files have no room.
    public static let locationId = "location"
    public static let photosId = "photos"
    public static let filesId = "files"

    /// All baked-in tab features, in tab order. The join UI is
    /// not here: the host renders it as the pre-enrollment gate.
    public static let bakedIn: [TinyWebFeature] = [
        TinyWebFeature(id: peopleId, title: "People", systemImage: "person.2") { services in
            AnyView(PeopleView(model: services.model))
        },
        TinyWebFeature(id: chatId, title: "Messages", systemImage: "bubble.left.and.bubble.right") { services in
            AnyView(ChatView(model: services.model))
        },
        TinyWebFeature(id: eventsId, title: "Events", systemImage: "calendar") { services in
            AnyView(EventsView(model: services.model))
        },
        TinyWebFeature(id: settingsId, title: "Settings", systemImage: "gearshape") { services in
            AnyView(SettingsView(model: services.model))
        },
    ]

    /// Box ids are aliases for client features: `messages` is
    /// `chat` and `calendar` is `events`. A config that still
    /// lists "join" is accepted and ignored: joining is the
    /// gate before the tabs, not a tab of its own.
    public static func normalizedEnabledApps(_ config: FamilyConfig) -> Set<String>? {
        guard let enabled = config.enabledApps else { return nil }
        var set = Set(enabled.map { $0.lowercased() })
        if set.contains("messages") { set.insert(chatId) }
        if set.contains("calendar") { set.insert(eventsId) }
        set.remove(joinId)
        set.remove(settingsId)
        return set
    }

    public static func isVisible(featureId: String, config: FamilyConfig, isEnrolled: Bool) -> Bool {
        if featureId == joinId { return false }
        // Settings is this phone's own page, not a family app:
        // every enrolled phone gets it, whatever the family
        // configuration lists, and no unenrolled phone does.
        if featureId == settingsId { return isEnrolled }
        guard isEnrolled else { return false }
        guard let enabled = normalizedEnabledApps(config) else { return true }
        switch featureId {
        case peopleId:
            return enabled.contains(peopleId) || enabled.contains(chatId)
        default:
            return enabled.contains(featureId)
        }
    }

    public static func visibleFeatures(config: FamilyConfig, isEnrolled: Bool) -> [TinyWebFeature] {
        bakedIn.filter { isVisible(featureId: $0.id, config: config, isEnrolled: isEnrolled) }
    }

    public static func visibleFeatureIds(config: FamilyConfig, isEnrolled: Bool) -> [String] {
        visibleFeatures(config: config, isEnrolled: isEnrolled).map(\.id)
    }

    /// Whether a box app id with no feature of its own (such as
    /// `location` or `photos`) is enabled. Unrestricted (`nil`)
    /// enables everything, exactly like `isVisible`.
    public static func isBoxAppEnabled(
        _ appId: String, config: FamilyConfig, isEnrolled: Bool
    ) -> Bool {
        guard isEnrolled else { return false }
        guard let enabled = normalizedEnabledApps(config) else { return true }
        return enabled.contains(appId.lowercased())
    }

    // MARK: House rooms

    /// Bedrooms ride with chat: shown under the same rule as the
    /// living room, with people following chat as in `isVisible`.
    public static func isBedroomsVisible(config: FamilyConfig, isEnrolled: Bool) -> Bool {
        isVisible(featureId: chatId, config: config, isEnrolled: isEnrolled)
    }

    public static func isLivingRoomVisible(config: FamilyConfig, isEnrolled: Bool) -> Bool {
        isVisible(featureId: chatId, config: config, isEnrolled: isEnrolled)
    }

    public static func isKitchenVisible(config: FamilyConfig, isEnrolled: Bool) -> Bool {
        isVisible(featureId: eventsId, config: config, isEnrolled: isEnrolled)
    }

    /// The family map card inside the kitchen (and the map link
    /// on a bedroom's location card, the map's other House entry).
    public static func isFamilyMapVisible(config: FamilyConfig, isEnrolled: Bool) -> Bool {
        isBoxAppEnabled(locationId, config: config, isEnrolled: isEnrolled)
    }

    /// The photo wall section inside the living room only; the
    /// bulletin chat itself is gated by the living-room card.
    public static func isPhotoWallVisible(config: FamilyConfig, isEnrolled: Bool) -> Bool {
        isBoxAppEnabled(photosId, config: config, isEnrolled: isEnrolled)
    }

    /// Whether a House room shows on the house home screen.
    ///
    /// Deliberately ungated: the Game Room, the Front Door and the
    /// Utility Room always show for an enrolled phone, because the
    /// box has no app ids for games, joining or this phone's own
    /// settings — there is nothing to gate them on. The Watch entry
    /// inside the Living Room is ungated for the same reason. That
    /// is a choice, not an omission. `files` likewise has no House
    /// room of its own today, so it gates nothing here.
    public static func isHouseRoomVisible(
        _ room: HouseRoomID, config: FamilyConfig, isEnrolled: Bool
    ) -> Bool {
        switch room {
        case .bedroom, .livingRoom:
            return isLivingRoomVisible(config: config, isEnrolled: isEnrolled)
        case .kitchen:
            return isKitchenVisible(config: config, isEnrolled: isEnrolled)
        case .gameRoom, .frontDoor, .utilityRoom:
            return isEnrolled
        }
    }
}

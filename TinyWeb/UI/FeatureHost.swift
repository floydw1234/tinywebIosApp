import Foundation

/// One baked-in feature ("App") module descriptor. No downloaded
/// code: features ship in the binary and are shown/hidden by the
/// server-driven family configuration.
public struct TinyWebFeature {
    public let id: String
    public let title: String
    public let systemImage: String

    public init(id: String, title: String, systemImage: String) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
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
    /// a tab or a screen instead (see below).
    public static let locationId = "location"
    public static let photosId = "photos"

    /// All baked-in tab features, in tab order. The join UI is
    /// not here: the host renders it as the pre-enrollment gate.
    public static let bakedIn: [TinyWebFeature] = [
        TinyWebFeature(id: peopleId, title: "People", systemImage: "person.2"),
        TinyWebFeature(id: chatId, title: "Messages", systemImage: "bubble.left.and.bubble.right"),
        TinyWebFeature(id: eventsId, title: "Events", systemImage: "calendar"),
        TinyWebFeature(id: settingsId, title: "Settings", systemImage: "gearshape"),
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

    // MARK: The tabs and what is in them

    /// Chats, Photos and Calendar each go with the app they show.
    ///
    /// Deliberately ungated: TV & games and More always show for an
    /// enrolled phone, because the box has no app ids for games, the
    /// TV, joining or this phone's own settings — there is nothing to
    /// gate them on. That is a choice, not an omission. `files`
    /// likewise has no tab of its own, so it gates nothing here.
    public static func isTabVisible(_ tab: AppTab, config: FamilyConfig, isEnrolled: Bool) -> Bool {
        switch tab {
        case .chats: return isLivingRoomVisible(config: config, isEnrolled: isEnrolled)
        case .photos: return isPhotoWallVisible(config: config, isEnrolled: isEnrolled)
        case .calendar: return isKitchenVisible(config: config, isEnrolled: isEnrolled)
        case .games, .more: return isEnrolled
        }
    }

    /// People in Chats: shown under the same rule as the groups
    /// there, with people following chat as in `isVisible`.
    public static func isBedroomsVisible(config: FamilyConfig, isEnrolled: Bool) -> Bool {
        isVisible(featureId: chatId, config: config, isEnrolled: isEnrolled)
    }

    public static func isLivingRoomVisible(config: FamilyConfig, isEnrolled: Bool) -> Bool {
        isVisible(featureId: chatId, config: config, isEnrolled: isEnrolled)
    }

    public static func isKitchenVisible(config: FamilyConfig, isEnrolled: Bool) -> Bool {
        isVisible(featureId: eventsId, config: config, isEnrolled: isEnrolled)
    }

    /// The family map in More (and where someone is, in the chat with
    /// them, the other way to the map).
    public static func isFamilyMapVisible(config: FamilyConfig, isEnrolled: Bool) -> Bool {
        isBoxAppEnabled(locationId, config: config, isEnrolled: isEnrolled)
    }

    public static func isPhotoWallVisible(config: FamilyConfig, isEnrolled: Bool) -> Bool {
        isBoxAppEnabled(photosId, config: config, isEnrolled: isEnrolled)
    }
}

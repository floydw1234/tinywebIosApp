import Foundation
import SwiftUI

/// Host-provided services handed to every feature module.
/// Features must go through this, never globals.
public struct FeatureHostServices {
    public let model: AppModel

    public init(model: AppModel) { self.model = model }

    /// Enrollment state machine (Keychain-backed in the app).
    @MainActor public var enrollmentManager: EnrollmentManager { model.enrollmentManager }
    /// Signed client when enrolled, else nil.
    @MainActor public var client: TinyWebClient? { model.signedClient }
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

    /// `messages` is an alias for `chat`. A config that still
    /// lists "join" is accepted and ignored: joining is the
    /// gate before the tabs, not a tab of its own.
    public static func normalizedEnabledApps(_ config: FamilyConfig) -> Set<String>? {
        guard let enabled = config.enabledApps else { return nil }
        var set = Set(enabled.map { $0.lowercased() })
        if set.contains("messages") { set.insert(chatId) }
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
}

import SwiftUI

/// Native Swift TinyWeb app: a thin plugin shell. Baked-in
/// features come from `FeatureRegistry`; visibility is driven
/// by the server-side family configuration.
@main
struct TinyWebApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            AppShell(model: model)
                .task { await model.bootstrap() }
        }
    }
}

/// Shell: joining is a gate, not a tab. Before enrollment
/// (and while waiting to be let in) the gate fills the screen
/// with no tab bar; only an enrolled phone sees the tab bar
/// (People, Messages, Events per the family configuration,
/// plus this phone's Settings).
struct AppShell: View {
    @ObservedObject var model: AppModel

    var body: some View {
        switch model.shellRoute {
        case .startGate, .pendingGate:
            EnrollmentGateView(model: model)
        case .tabs:
            TabView(selection: $model.selectedFeatureId) {
                ForEach(model.visibleFeatures, id: \.id) { feature in
                    feature.makeRoot(model.hostServices)
                        .tabItem { Label(feature.title, systemImage: feature.systemImage) }
                        .tag(feature.id)
                }
            }
            .onChange(of: model.visibleFeatures.map(\.id)) { _, ids in
                if !ids.contains(model.selectedFeatureId) {
                    model.selectedFeatureId = ids.first ?? FeatureRegistry.peopleId
                }
            }
        }
    }
}

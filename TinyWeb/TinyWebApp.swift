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

/// Registry-driven shell: TabView (floating glass tab bar on
/// iOS 26+) with one NavigationStack per visible feature.
struct AppShell: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let services = model.hostServices
        TabView(selection: $model.selectedFeatureId) {
            ForEach(model.visibleFeatures, id: \.id) { feature in
                feature.makeRoot(services)
                .tabItem { Label(feature.title, systemImage: feature.systemImage) }
                .tag(feature.id)
            }
        }
        .onChange(of: model.visibleFeatures.map(\.id)) { _, ids in
            if !ids.contains(model.selectedFeatureId) {
                model.selectedFeatureId = FeatureRegistry.joinId
            }
        }
    }
}

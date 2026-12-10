import SwiftUI

/// Native Swift TinyWeb app. Before enrollment the gate fills
/// the screen; an enrolled phone sees the House.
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

/// Shell: joining is a gate, not a room. Before enrollment (and
/// while waiting to be let in) the gate fills the screen; only
/// an enrolled phone sees the House.
struct AppShell: View {
    @ObservedObject var model: AppModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            switch model.shellRoute {
            case .startGate, .pendingGate:
                EnrollmentGateView(model: model)
            case .house:
                ZStack {
                    HouseView(model: model)
                    CallOverlayView(model: model)
                    GroupCallOverlayView(model: model)
                }
            }
        }
        .sheet(item: $model.voiceNoteOffer) { offer in
            VoiceNoteOfferSheet(model: model, offer: offer)
        }
        .onOpenURL { url in model.handleRemoteInviteURL(url) }
        .onAppear { model.setAppActive(scenePhase == .active) }
        .onChange(of: scenePhase) { _, phase in
            model.setAppActive(phase == .active)
        }
    }
}

import SwiftUI

/// Native Swift TinyWeb app. Before enrollment the gate fills
/// the screen; an enrolled phone sees the House.
@main
struct TinyWebApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup {
            AppShell(phone: delegate.phone)
                .task { await delegate.phone.model.bootstrap() }
        }
    }
}

/// Shell: joining is a gate, not a room. Before enrollment (and
/// while waiting to be let in) the gate fills the screen; only
/// an enrolled phone sees the House.
struct AppShell: View {
    @ObservedObject var phone: PhoneModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        // A family's screens are its own: switching builds fresh
        // ones, so nothing half-typed for one family is left on
        // another's.
        FamilyShell(phone: phone, model: phone.model)
            .id(ObjectIdentifier(phone.model))
            .onAppear { phone.setAppActive(scenePhase == .active) }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { phone.enteredBackground() }
                phone.setAppActive(phase == .active)
            }
    }
}

/// The family on screen, and the phone's one call over it: that
/// family's, or another family's while its call is live.
struct FamilyShell: View {
    @ObservedObject var phone: PhoneModel
    @ObservedObject var model: AppModel

    var body: some View {
        Group {
            // shim-familystore-fatal-visible: an unreadable persisted
            // family store blocks the whole app — no gate, house, or
            // overlay is reachable on an assumed-empty store.
            if let storeFatalMessage = model.storeFatalMessage {
                StoreFatalView(
                    message: storeFatalMessage,
                    onRetry: { Task { await model.retryStoreOpen() } },
                    onErase: { model.resetEnrollment() })
            } else {
                switch model.shellRoute {
                case .startGate, .pendingGate:
                    EnrollmentGateView(model: model)
                case .house:
                    ZStack {
                        HouseView(model: model)
                        CallOverlayView(model: phone.callModel ?? model)
                        GroupCallOverlayView(model: model)
                    }
                }
            }
        }
        .sheet(item: Binding(
            get: { model.missedCalls.voiceNoteOffer },
            set: { model.missedCalls.voiceNoteOffer = $0 })) { offer in
            VoiceNoteOfferSheet(model: model, offer: offer)
        }
        .sheet(isPresented: Binding(
            get: { model.joining.showsRemoteJoin && model.storeFatalMessage == nil },
            set: { model.joining.showsRemoteJoin = $0 })) {
            RemoteJoinSheet(model: model)
        }
        .alert("You're in", isPresented: $phone.tellsParentsReadChats) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(PhoneModel.parentsReadChatsNote)
        }
        // Both a tinyweb:// link and an https one Apple hands over.
        .onOpenURL { openInvite($0) }
    }

    /// iOS shows one sheet at a time, so a scanner or a composer left
    /// open would hide the join screen.
    func openInvite(_ url: URL) {
        let covered = model.joining.showsRemoteJoin ? nil : UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow?.rootViewController }
            .first { $0.presentedViewController != nil }
        guard let covered else { return model.joining.handleRemoteInviteURL(url) }
        covered.dismiss(animated: false) { model.joining.handleRemoteInviteURL(url) }
    }
}

/// Blocking store-open failure (shim-familystore-fatal-visible): the
/// saved families could not be opened, so nothing else in the app is
/// reachable. Retry re-opens the store; erasing is the existing
/// explicit reset and is the only path that discards the unreadable
/// record.
struct StoreFatalView: View {
    let message: String
    var onRetry: () -> Void
    var onErase: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Text("Your saved families can't be opened")
                .font(.headline)
            Text(message)
                .foregroundColor(.red)
            Button("Try again", action: onRetry)
                .buttonStyle(.borderedProminent)
            Button("Erase saved families and start over", role: .destructive, action: onErase)
                .buttonStyle(.bordered)
        }
        .padding()
    }
}

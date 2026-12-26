import SwiftUI

/// "Sign in on a computer": scan its code, and the computers
/// signed in now, each with a way to sign it out.
struct WebSigninCard: View {
    @ObservedObject var model: AppModel
    @ObservedObject var signin: WebSigninModel
    @State private var showScanner = false

    init(model: AppModel) {
        self.model = model
        self.signin = model.webSignin
    }

    static func day(_ seconds: UInt64) -> String {
        Date(timeIntervalSince1970: TimeInterval(seconds))
            .formatted(.dateTime.month(.wide).day())
    }

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("Sign in on a computer").font(.title3).bold()
                Text("Open your family's TinyWeb page on a computer, then scan the code it shows. You'll see what the computer is asking to do before you say yes. A computer can never read messages or let anyone into the family.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Button {
                    showScanner = true
                } label: {
                    Label("Scan the computer's code", systemImage: "qrcode.viewfinder")
                }
                .buttonStyle(.borderedProminent)
                WebSigninResult(signin: signin)
                ForEach(signin.passes) { pass in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(WebSigninWords.name(pass.label))
                            Text(WebSigninWords.row(pass, until: Self.day(pass.expires_at)))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Sign out") { Task { await signin.signOut(pass) } }
                    }
                }
            }
        }
        .task { await signin.load() }
        .sheet(isPresented: $showScanner) {
            CodeScannerSheet(
                title: "Scan the computer's code",
                onCode: { model.handleSettingsScan($0) },
                onUnavailable: { model.showError($0) }
            )
        }
        .webSigninQuestion(model)
    }
}

extension View {
    /// Asks before a scanned computer is signed in. Every screen whose
    /// scanner takes a computer's code needs it.
    func webSigninQuestion(_ model: AppModel) -> some View {
        modifier(WebSigninQuestionSheet(model: model, signin: model.webSignin))
    }
}

private struct WebSigninQuestionSheet: ViewModifier {
    let model: AppModel
    @ObservedObject var signin: WebSigninModel

    func body(content: Content) -> some View {
        content.sheet(item: Binding(
            get: { signin.pending },
            set: { if $0 == nil { signin.cancel() } }
        )) { request in
            WebSigninQuestion(
                request: request,
                family: model.activeFamily.map { model.householdDisplayName(for: $0) } ?? "your family",
                until: WebSigninCard.day(signin.now() + WebSignin.passSeconds),
                onYes: { Task { await signin.approve(request) } },
                onCancel: { signin.cancel() })
        }
    }
}

/// What came of the last computer's code: signed in, or why not.
struct WebSigninResult: View {
    @ObservedObject var signin: WebSigninModel

    var body: some View {
        if let message = signin.message {
            Text(message).font(.subheadline)
        }
    }
}

/// What a computer is asking for, before anything is signed.
struct WebSigninQuestion: View {
    let request: WebSigninRequest
    let family: String
    let until: String
    let onYes: () -> Void
    let onCancel: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Sign in on a computer?").font(.title2).bold()
                    .accessibilityAddTraits(.isHeader)
                Text(WebSigninWords.asks(request, family: family, until: until))
                // A code with an unknown scope is refused before this.
                if let scope = request.scope {
                    Text(WebSigninWords.can(scope))
                    Text(WebSigninWords.cannot(scope))
                }
                Text(WebSigninWords.onlyIfYou).bold()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 10) {
                Button(action: onYes) { Text("Sign in").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent)
                Button(role: .cancel, action: onCancel) { Text("Cancel").frame(maxWidth: .infinity) }
                    .buttonStyle(.bordered)
            }
            .controlSize(.large)
            .padding(24)
        }
    }
}

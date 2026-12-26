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

    private static func day(_ seconds: UInt64) -> String {
        Date(timeIntervalSince1970: TimeInterval(seconds))
            .formatted(.dateTime.month(.wide).day())
    }

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("Sign in on a computer").font(.title3).bold()
                Text("Open the Living Room upload page on a computer, then scan the code it shows. The computer can add movies and shows for 30 days. It can't read messages.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Button {
                    showScanner = true
                } label: {
                    Label("Scan the computer's code", systemImage: "qrcode.viewfinder")
                }
                .buttonStyle(.borderedProminent)
                if let message = signin.message {
                    Text(message).font(.subheadline)
                }
                ForEach(signin.passes) { pass in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(pass.label.isEmpty ? "A computer" : pass.label)
                            Text("Signed in until \(Self.day(pass.expires_at))")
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
        .alert(
            "Sign in on a computer?",
            isPresented: Binding(
                get: { signin.pending != nil },
                set: { if !$0 { signin.cancel() } }
            ),
            presenting: signin.pending
        ) { request in
            Button("Sign in") { Task { await signin.approve(request) } }
            Button("Cancel", role: .cancel) { signin.cancel() }
        } message: { request in
            Text("\(request.label.isEmpty ? "A computer" : request.label) wants to sign in as you until \(Self.day(signin.now() + WebSignin.passSeconds)). It can add movies and shows to the Living Room. It can't read your messages. Only say yes if you just opened the sign-in page on a computer in front of you.")
        }
    }
}

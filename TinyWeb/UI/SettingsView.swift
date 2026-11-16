import SwiftUI

/// Settings feature (id `settings`): this phone and its family,
/// plus joining or setting up another family by scanning a code.
/// Same glass cards and plain words as the rest of the app.
/// Nobody types a code: every code moves by camera.
struct SettingsView: View {
    @ObservedObject var model: AppModel
    @State private var showEntryScanner = false

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(spacing: 16) {
                        ErrorBanner(model: model)
                        yourFamilyCard
                        joinOrSetUpCard
                        if model.showsRecoveryBackup {
                            RecoveryBackupCard(model: model)
                        }
                    }
                    .padding()
                }
                .refreshable { await model.loadUsers() }
            }
            .navigationTitle("Settings")
            .task { if model.users.isEmpty { await model.loadUsers() } }
            .sheet(isPresented: $showEntryScanner) {
                CodeScannerSheet(
                    title: "Scan a code",
                    onCode: { model.handleSettingsScannedCode($0) },
                    onUnavailable: { model.showError($0) }
                )
            }
        }
    }

    private var yourFamilyCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("Your family").font(.title3).bold()
                row("Family box", model.configuration.baseURL.absoluteString)
                if let meta = model.meta {
                    row("Your name", meta.displayName)
                    row("This phone", meta.deviceLabel)
                }
                if !model.users.isEmpty {
                    row("People in your family", "\(model.users.count)")
                }
            }
        }
    }

    private var joinOrSetUpCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Join or set up").font(.title3).bold()
                Text("Scan the code inside a family box to set up a new family, or a code a parent shows you to join theirs.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Button {
                    showEntryScanner = true
                } label: {
                    Label("Scan a code to join or set up", systemImage: "qrcode.viewfinder")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                if let settingsScanMessage = model.settingsScanMessage {
                    Text(settingsScanMessage)
                        .font(.subheadline).foregroundStyle(.red)
                }
            }
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(label).font(.subheadline).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(.subheadline).multilineTextAlignment(.trailing)
        }
    }
}

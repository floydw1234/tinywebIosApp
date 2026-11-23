import SwiftUI

/// Settings feature (id `settings`): this phone and its
/// families, plus setting up another family by scanning its
/// box code. Same glass cards and plain words as the rest of
/// the app. Nobody types a code: every code moves by camera.
/// Tap a family to switch to it — People, Messages and Events
/// always show the active family only.
struct SettingsView: View {
    @ObservedObject var model: AppModel
    /// True when hosted inside another navigation stack (the
    /// Utility Room); the content itself is unchanged.
    var embedded: Bool = false
    @State private var showEntryScanner = false

    var body: some View {
        if embedded {
            content
        } else {
            NavigationStack { content }
        }
    }

    private var content: some View {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(spacing: 16) {
                        ErrorBanner(model: model)
                        yourFamiliesCard
                        boxSyncCard
                        PeoplePermissionsCard(model: model)
                        LocationSharingSection(model: model)
                        if model.isPending {
                            PendingCard(model: model)
                        }
                        joinOrSetUpCard
                        if model.entryRoute != nil {
                            NameCard(model: model)
                        }
                    }
                    .padding()
                }
                .refreshable {
                    await model.loadUsers()
                    await model.loadSyncStatus()
                    await model.loadFamilyPermissions()
                }
            }
            .navigationTitle("Settings")
            .task {
                if model.users.isEmpty { await model.loadUsers() }
                await model.loadSyncStatus()
                await model.loadFamilyPermissions()
            }
            .sheet(isPresented: $showEntryScanner) {
                CodeScannerSheet(
                    title: "Scan a code",
                    onCode: { model.handleSettingsScannedCode($0) },
                    onUnavailable: { model.showError($0) }
                )
            }
    }

    private var yourFamiliesCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("Your families").font(.title3).bold()
                ForEach(model.families) { family in
                    Button {
                        Task { await model.switchFamily(id: family.id) }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(family.nodeURLString)
                                    .font(.subheadline)
                                Text(family.meta.displayName)
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if family.id == model.activeFamilyId {
                                Label("Active", systemImage: "checkmark.circle.fill")
                                    .font(.subheadline)
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.plain)
                    .disabled(family.id == model.activeFamilyId)
                }
                if let meta = model.meta {
                    row("This phone", meta.deviceLabel)
                }
                if !model.users.isEmpty {
                    row("People in your family", "\(model.users.count)")
                }
            }
        }
    }

    private var boxSyncCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("Box sync").font(.title3).bold()
                if let message = model.syncStatusError {
                    Text(message)
                        .font(.subheadline).foregroundStyle(.secondary)
                } else if let status = model.syncStatus {
                    Text(BoxSyncFormatting.ownBoxLine(
                        records: status.own_records, blobs: status.own_blobs))
                        .font(.subheadline)
                    if status.peers.isEmpty {
                        Text("No other boxes yet.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    } else {
                        ForEach(status.peers.indices, id: \.self) { index in
                            peerBlock(status.peers[index])
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func peerBlock(_ peer: SyncPeerStatus) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(peer.hostname).font(.subheadline).bold()
                Spacer()
                Text(BoxSyncFormatting.trustedLabel(peer.trusted))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let unix = peer.last_round_unix {
                Text(BoxSyncFormatting.lastSyncLine(unix: unix, formatTime: AppModel.formatTime))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(BoxSyncFormatting.peerStateLine(peer))
                .font(.subheadline)
        }
        .padding(.top, 4)
    }

    private var joinOrSetUpCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Join or set up").font(.title3).bold()
                Text("Scan a setup code from a family box, or a parent invite, to add another family.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Button {
                    showEntryScanner = true
                } label: {
                    Label("Scan a code", systemImage: "qrcode.viewfinder")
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

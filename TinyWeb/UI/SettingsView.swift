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
    /// The device whose "Revoke access" tap is awaiting its
    /// hard confirmation; nil when no confirmation is shown.
    @State private var devicePendingRevoke: NodeDevice?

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
                        yourDevicesCard
                        BackupKeyCard(model: model)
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
                    await model.loadMyDevices()
                    await model.loadSyncStatus()
                    await model.loadFamilyPermissions()
                }
            }
            .navigationTitle("Settings")
            .task {
                if model.users.isEmpty { await model.loadUsers() }
                await model.loadMyDevices()
                await model.loadSyncStatus()
                await model.loadFamilyPermissions()
            }
            .confirmationDialog(
                "Revoke this device?",
                isPresented: revokeConfirmationBinding,
                titleVisibility: .visible
            ) {
                Button("Revoke access", role: .destructive) {
                    if let device = devicePendingRevoke {
                        Task { await model.revokeMyDevice(device) }
                    }
                    devicePendingRevoke = nil
                }
                Button("Cancel", role: .cancel) { devicePendingRevoke = nil }
            } message: {
                Text("It will no longer be able to use tinyweb as you. This cannot be undone from the app.")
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
                if !model.users.isEmpty {
                    row("People in your family", "\(model.users.count)")
                }
            }
        }
    }

    private var yourDevicesCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("Your devices").font(.title3).bold()
                if model.isLoadingMyDevices, model.myDevices.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Loading your devices…")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                if let error = model.myDevicesError {
                    Text(error)
                        .font(.subheadline).foregroundStyle(.red)
                    Button("Try again") {
                        Task { await model.loadMyDevices() }
                    }
                    .font(.subheadline)
                }
                if !model.myDevices.isEmpty {
                    ForEach(model.myDevices, id: \.device_pubkey) { device in
                        deviceRow(device)
                    }
                } else if !model.isLoadingMyDevices, model.myDevicesError == nil {
                    Text("No devices found.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private func deviceRow(_ device: NodeDevice) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(deviceDisplayName(device)).font(.subheadline)
                if model.isThisPhone(device) {
                    Text("This phone")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            // The current device gets no revoke button: revoking
            // the phone in your hand would lock you out with no
            // way back in from the app.
            if !model.isThisPhone(device) {
                Button {
                    devicePendingRevoke = device
                } label: {
                    Text("Revoke access").foregroundStyle(.red)
                }
                .buttonStyle(.plain)
                .font(.subheadline)
            }
        }
    }

    private func deviceDisplayName(_ device: NodeDevice) -> String {
        let label = device.label.trimmingCharacters(in: .whitespacesAndNewlines)
        return label.isEmpty ? TinyWebHex.short(device.device_pubkey) : label
    }

    private var revokeConfirmationBinding: Binding<Bool> {
        Binding(
            get: { devicePendingRevoke != nil },
            set: { if !$0 { devicePendingRevoke = nil } }
        )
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

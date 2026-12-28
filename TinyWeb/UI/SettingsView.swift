import SwiftUI

/// Settings feature (id `settings`): this phone and its
/// families, plus setting up another family by scanning its
/// box code. Same glass cards and plain words as the rest of
/// the app. Nobody types a code: every code moves by camera.
/// Tap a family to switch to it — every tab shows the active family
/// only.
struct SettingsView: View {
    @ObservedObject var model: AppModel
    /// True when hosted inside another navigation stack (More); the
    /// content itself is unchanged.
    var embedded: Bool = false
    @State private var showEntryScanner = false
    @State private var familyToForget: FamilyRecord?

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
                        WebSigninCard(model: model)
                        BoxAddressCard(model: model)
                        boxSyncCard
                        PeoplePermissionsCard(model: model)
                        LocationSharingSection(model: model)
                        if model.isPending {
                            PendingCard(model: model)
                        }
                        joinOrSetUpCard
                        JoinWithLinkCard(model: model)
                        if model.houseCan.may(.representFamily) {
                            neighborhoodsCard
                        }
                    }
                    .padding()
                }
                .nameStepSheet(model: model)
                .refreshable {
                    await model.loadUsers()
                    await model.deviceList.loadMyDevices()
                    await model.loadSyncStatus()
                    await model.people.loadFamilyPermissions()
                }
            }
            .navigationTitle("Settings")
            .task {
                if model.users.isEmpty { await model.loadUsers() }
                await model.deviceList.loadMyDevices()
                await model.loadSyncStatus()
                await model.people.loadFamilyPermissions()
            }
            .sheet(isPresented: $showEntryScanner) {
                CodeScannerSheet(
                    title: "Scan a code",
                    onCode: { model.handleSettingsScan($0) },
                    onUnavailable: { model.showError($0) }
                )
            }
    }

    private var yourFamiliesCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("Your families").font(.title3).bold()
                ForEach(model.switcherFamilies) { family in
                    VStack(alignment: .leading, spacing: 6) {
                        Button {
                            Task { await model.switchFamily(id: family.id) }
                        } label: {
                            WordsRow {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(model.householdDisplayName(for: family))
                                        .font(.subheadline)
                                    Text(family.nodeURLString)
                                        .font(.caption).foregroundStyle(.secondary)
                                    Text(family.meta.displayName)
                                        .font(.caption).foregroundStyle(.secondary)
                                    if let kindCaption = family.kindCaption {
                                        Text(kindCaption)
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    if let membershipCaption = family.membershipCaption {
                                        Text(membershipCaption)
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                FamilyNewsDot(shown: model.hasNews(familyId: family.id))
                                if family.id == model.activeFamilyId {
                                    Label("Active", systemImage: "checkmark.circle.fill")
                                        .font(.subheadline)
                                }
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.plain)
                        .disabled(family.id == model.activeFamilyId)
                        Button("Forget this family", role: .destructive) {
                            familyToForget = family
                        }
                        .font(.subheadline)
                    }
                }
                if !model.users.isEmpty {
                    row("People in your family", "\(model.users.count)")
                }
            }
        }
        .confirmationDialog(
            "Forget this family? This phone will forget its sign-in for this family, and you will need to join again to use it here.",
            isPresented: Binding(
                get: { familyToForget != nil },
                set: { if !$0 { familyToForget = nil } }),
            titleVisibility: .visible
        ) {
            Button("Forget this family", role: .destructive) {
                if let family = familyToForget {
                    familyToForget = nil
                    Task { await model.forgetFamily(id: family.id) }
                }
            }
            Button("Cancel", role: .cancel) { familyToForget = nil }
        }
    }

    private var yourDevicesCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("Your devices").font(.title3).bold()
                if model.deviceList.isLoadingMyDevices, model.deviceList.myDevices.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Loading your devices…")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                if let error = model.deviceList.myDevicesError {
                    Text(error)
                        .font(.subheadline).foregroundStyle(.red)
                    Button("Try again") {
                        Task { await model.deviceList.loadMyDevices() }
                    }
                    .font(.subheadline)
                }
                if !model.deviceList.myDevices.isEmpty {
                    ForEach(model.deviceList.myDevices, id: \.device_pubkey) { device in
                        deviceRow(device)
                    }
                } else if !model.deviceList.isLoadingMyDevices, model.deviceList.myDevicesError == nil {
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
        }
    }

    private func deviceDisplayName(_ device: NodeDevice) -> String {
        let label = device.label.trimmingCharacters(in: .whitespacesAndNewlines)
        return label.isEmpty ? TinyWebHex.short(device.device_pubkey) : label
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
                if let settingsScanMessage = model.joining.settingsScanMessage {
                    Text(settingsScanMessage)
                        .font(.subheadline).foregroundStyle(.red)
                }
            }
        }
    }

    private var neighborhoodsCard: some View {
        NavigationLink(value: HouseDestination.neighborhoodList) {
            GlassCard {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Neighborhoods").font(.title3).bold()
                        Text("Start one with other families, or answer an invite.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func row(_ label: String, _ value: String) -> some View {
        DetailRow(label: label, value: value)
    }
}

import SwiftUI

/// People & permissions card for the Utility Room: who is in
/// the household, what role each person has, how much of a
/// Member/Fledgling's messaging an admin may see, and whether
/// household monitoring is on. Same glass cards and plain words
/// as the rest of the app. The box enforces every change; its
/// refusal is shown in plain words, never swallowed.
struct PeoplePermissionsCard: View {
    @ObservedObject var model: AppModel
    @State private var selectedMemberId: String?

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("People & permissions").font(.title3).bold()
                if let error = model.familyPermissionsError {
                    Text(error)
                        .font(.subheadline).foregroundStyle(.red)
                }
                if model.isFamilyFounder, !model.isClanFamily,
                   let rosterError = model.rosterPushError {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(rosterError)
                            .font(.subheadline).foregroundStyle(.red)
                        Button {
                            Task { await model.retryRosterPush() }
                        } label: {
                            Label("Retry", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.glass)
                        .disabled(model.isRosterPushing)
                    }
                }
                if model.isLoadingFamilyPermissions, model.familyRoles.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Loading people…")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                } else if model.isFamilyAdmin {
                    membersList
                } else if let own = model.myFamilyMemberRole {
                    readOnlyCard(own: own)
                } else if model.familyPermissionsError == nil {
                    Text("Your role will appear here once the box answers.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                // No monitoring concepts in the neighborhood.
                if NeighborhoodPolicy.showsMonitoring(isClan: model.isClanFamily) {
                    monitoringRow
                }
            }
        }
        // No `.task` load here: the hosting Settings view loads
        // permissions once on appearance, and the model coalesces
        // concurrent loads, so this card must not load again.
        .task { await model.loadMonitoringFlagCounts() }
        .sheet(item: selectedMember) { target in
            MemberPermissionsSheet(model: model, target: target)
        }
    }

    // MARK: Admin members list

    private var membersList: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(model.familyRoles) { entry in
                memberRow(entry)
            }
            if model.familyRoles.isEmpty, model.familyPermissionsError == nil {
                Text("No one is in this household yet.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func memberRow(_ entry: FamilyMemberRole) -> some View {
        // While the last load failed the rows are stale: show them,
        // but do not let them be acted on until a load succeeds.
        let manageable = model.familyPermissionsError == nil
            && FamilyPermissions.canManage(
            viewerRole: model.myFamilyRole,
            viewerMember: model.myPubkeyHex,
            target: entry)
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(displayName(for: entry)).font(.subheadline)
                Text(entry.role.displayName)
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let count = model.monitoringFlagCounts[entry.member], count > 0 {
                Text("\(count)")
                    .font(.caption).bold()
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.red.opacity(0.85), in: Capsule())
                    .foregroundStyle(.white)
            }
            if manageable {
                Image(systemName: "chevron.right")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            if manageable { selectedMemberId = entry.member }
        }
        .accessibilityAddTraits(manageable ? .isButton : [])
    }

    // MARK: Read-only card for non-admin members

    private func readOnlyCard(own: FamilyMemberRole) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            row("Your role", own.role.displayName)
            if !model.isClanFamily {
                if own.role == .user {
                    kidMonitoringSection
                } else if let level = model.myVisibilityLevel {
                    row("Your monitoring level", level.displayName)
                }
                if let monitoring = model.familyMonitoring {
                    row("Household monitoring", monitoring.enabled ? "On" : "Off")
                }
            }
        }
    }

    /// Read-only Monitoring section on the kid's own profile:
    /// monitoring is always disclosed to the kid, never hidden.
    @ViewBuilder
    private var kidMonitoringSection: some View {
        if let me = model.myPubkeyHex {
            let state = model.visibilityPresentation(for: me)
            VStack(alignment: .leading, spacing: 6) {
                Text("Monitoring").font(.subheadline).bold()
                row("Monitored", state.monitored ? "On" : "Off")
                row("Your visibility level", state.storedLevel.displayName)
                row("Sharing right now", state.liveLevel.displayName)
                if state.isDormant {
                    Text(FamilyVisibilityPresentation.dormantNote)
                        .font(.caption).foregroundStyle(.secondary)
                } else if state.showsStoredButInactive {
                    Text(FamilyVisibilityPresentation.storedButInactiveNote)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.top, 4)
        }
    }

    // MARK: Household monitoring

    @ViewBuilder
    private var monitoringRow: some View {
        if let monitoring = model.familyMonitoring {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Household monitoring: \(monitoring.enabled ? "On" : "Off")")
                        .font(.subheadline)
                    Spacer()
                    Toggle("Household monitoring", isOn: monitoringBinding)
                        .labelsHidden()
                        .disabled(!model.isFamilyFounder
                            || model.isChangingFamilyMonitoring
                            || model.isLoadingFamilyPermissions)
                }
                if !model.isFamilyFounder {
                    Text("Only the founder can change this.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.top, 4)
        }
    }

    private var monitoringBinding: Binding<Bool> {
        Binding(
            get: { model.familyMonitoring?.enabled ?? false },
            set: { newValue in
                Task { await model.setFamilyMonitoring(enabled: newValue) }
            }
        )
    }

    // MARK: Helpers

    private var selectedMember: Binding<FamilyMemberRole?> {
        Binding(
            get: {
                guard let selectedMemberId else { return nil }
                return model.familyRoles.first { $0.member == selectedMemberId }
            },
            set: { selectedMemberId = $0?.member }
        )
    }

    private func displayName(for entry: FamilyMemberRole) -> String {
        if let name = entry.name, !name.isEmpty { return name }
        return model.userName(forPubkeyHex: entry.member)
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(label).font(.subheadline).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(.subheadline).multilineTextAlignment(.trailing)
        }
    }
}

/// Detail sheet for one manageable member: role picker,
/// visibility picker (Member/Fledgling targets only) and
/// removal with a confirmation dialog. Every change goes to
/// the box and the sheet then shows the re-fetched state.
struct MemberPermissionsSheet: View {
    @ObservedObject var model: AppModel
    let target: FamilyMemberRole
    @Environment(\.dismiss) private var dismiss
    @State private var showRemoveConfirmation = false
    @State private var sponsorMemberId: String?
    /// The device whose "Revoke access" tap is awaiting its
    /// hard confirmation; nil when no confirmation is shown.
    @State private var devicePendingRevoke: NodeDevice?

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(spacing: 16) {
                        GlassCard {
                            VStack(alignment: .leading, spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(displayName).font(.title3).bold()
                                    Text("Currently: \(currentTarget.role.displayName)")
                                        .font(.subheadline).foregroundStyle(.secondary)
                                }
                                if let error = model.familyPermissionsError {
                                    Text(error)
                                        .font(.subheadline).foregroundStyle(.red)
                                }
                                rolePicker
                                if assignableRoles.contains(.fledgling) {
                                    sponsorPicker
                                }
                                if !model.isClanFamily,
                                   FamilyPermissions.canChangeVisibility(
                                    viewerRole: model.myFamilyRole, target: currentTarget) {
                                    visibilityPicker
                                }
                                if model.canRevokeDevice(target: currentTarget) {
                                    devicesSection
                                }
                                if FamilyPermissions.canRemove(
                                    viewerRole: model.myFamilyRole,
                                    viewerMember: model.myPubkeyHex,
                                    target: currentTarget) {
                                    removeButton
                                }
                                if currentTarget.role == .user, !model.isClanFamily {
                                    NavigationLink {
                                        MonitoringMemberView(
                                            model: model, member: currentTarget.member,
                                            memberName: displayName)
                                    } label: {
                                        Label("Messages", systemImage: "message")
                                            .frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(.glass)
                                }
                            }
                        }
                    }
                    .padding()
                }
            }
            .navigationTitle("Person")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task { await model.loadHouseholdMembers() }
            .confirmationDialog(
                "Revoke this device?",
                isPresented: revokeConfirmationBinding,
                titleVisibility: .visible
            ) {
                Button("Revoke access", role: .destructive) {
                    if let device = devicePendingRevoke {
                        Task {
                            await model.revokeDevice(
                                memberPubkey: target.member, device: device)
                        }
                    }
                    devicePendingRevoke = nil
                }
                Button("Cancel", role: .cancel) { devicePendingRevoke = nil }
            } message: {
                Text("It will no longer be able to use tinyweb. This cannot be undone from the app.")
            }
            .confirmationDialog(
                "Remove \(displayName) from the household?",
                isPresented: $showRemoveConfirmation,
                titleVisibility: .visible
            ) {
                Button("Remove from household", role: .destructive) {
                    Task {
                        if await model.removeFamilyMember(member: target.member) {
                            dismiss()
                        }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("They will no longer be part of this household.")
            }
        }
    }

    private var rolePicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Role").font(.subheadline).foregroundStyle(.secondary)
            Picker("Role", selection: roleBinding) {
                ForEach(assignableRoles, id: \.self) { role in
                    Text(role.displayName).tag(role)
                }
            }
            .pickerStyle(.segmented)
            .disabled(assignableRoles.isEmpty)
        }
    }

    /// Sponsor choice shown when the picked role is Fledgling:
    /// the box requires `fledgling_sponsor_member_pubkey` then.
    private var sponsorPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Sponsor").font(.subheadline).foregroundStyle(.secondary)
            Picker("Sponsor", selection: $sponsorMemberId) {
                Text("Pick a sponsor").tag(String?.none)
                ForEach(sponsorCandidates) { entry in
                    Text(entry.name ?? entry.member).tag(String?.some(entry.member))
                }
            }
            .pickerStyle(.menu)
        }
    }

    private var sponsorCandidates: [FamilyMemberRole] {
        model.familyRoles.filter { $0.member != target.member }
    }

    private var visibilityState: FamilyVisibilityPresentation {
        model.visibilityPresentation(for: currentTarget.member)
    }

    /// Monitored switch + visibility level for a kid. Shown only
    /// for `user` (kid) targets (see `canChangeVisibility`); the
    /// controls stay usable while the master is off and the box's
    /// refusal is shown as the plain dormant note, not an error.
    private var visibilityPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Monitoring").font(.subheadline).foregroundStyle(.secondary)
            HStack {
                Text("Monitored").font(.subheadline)
                Spacer()
                Toggle("Monitored", isOn: monitoredBinding)
                    .labelsHidden()
            }
            Picker("Visibility level", selection: visibilityBinding) {
                ForEach(FamilyVisibilityLevel.allCases, id: \.self) { level in
                    Text(level.displayName).tag(level)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            Text("Sharing right now: \(visibilityState.liveLevel.displayName)")
                .font(.caption).foregroundStyle(.secondary)
            if visibilityState.isDormant {
                Text(FamilyVisibilityPresentation.dormantNote)
                    .font(.caption).foregroundStyle(.secondary)
            } else if visibilityState.showsStoredButInactive {
                Text(FamilyVisibilityPresentation.storedButInactiveNote)
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let notice = model.familyVisibilityNotice {
                Text(notice)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// Founder-only device list for this member: every active
    /// device gets a Revoke action; revoked ones are shown as
    /// revoked with no action. Shown only when
    /// `model.canRevokeDevice(target:)` is true, so the founder
    /// themself never appears here as a target.
    @ViewBuilder
    private var devicesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Devices").font(.subheadline).foregroundStyle(.secondary)
            if let error = model.deviceRevokeError {
                Text(error)
                    .font(.subheadline).foregroundStyle(.red)
            }
            let devices = model.householdDevices(forMember: currentTarget.member)
            if devices.isEmpty {
                Text("No devices found.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            ForEach(devices, id: \.device_pubkey) { device in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(deviceLabel(device)).font(.subheadline)
                        if device.status == "revoked" {
                            Text("Revoked")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if device.status != "revoked" {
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
        }
        .padding(.top, 4)
    }

    private func deviceLabel(_ device: NodeDevice) -> String {
        let label = device.label.trimmingCharacters(in: .whitespacesAndNewlines)
        return label.isEmpty ? TinyWebHex.short(device.device_pubkey) : label
    }

    private var revokeConfirmationBinding: Binding<Bool> {
        Binding(
            get: { devicePendingRevoke != nil },
            set: { if !$0 { devicePendingRevoke = nil } }
        )
    }

    private var removeButton: some View {
        Button(role: .destructive) {
            showRemoveConfirmation = true
        } label: {
            Label("Remove from household", systemImage: "person.crop.circle.badge.minus")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glass)
        .padding(.top, 4)
    }

    // MARK: Bindings (server state is the source of truth)

    private var assignableRoles: [FamilyRole] {
        FamilyPermissions.assignableRoles(by: model.myFamilyRole)
    }

    private var currentTarget: FamilyMemberRole {
        model.familyRoles.first { $0.member == target.member } ?? target
    }

    private var roleBinding: Binding<FamilyRole> {
        Binding(
            get: { currentTarget.role },
            set: { newRole in
                guard newRole != currentTarget.role else { return }
                Task {
                    await model.setFamilyRole(
                        member: target.member, role: newRole,
                        fledglingSponsorMemberPubkey: newRole == .fledgling ? sponsorMemberId : nil)
                }
            }
        )
    }

    private var visibilityBinding: Binding<FamilyVisibilityLevel> {
        Binding(
            get: {
                FamilyPermissions.storedVisibilityLevel(
                    for: currentTarget.member, in: model.familyVisibility) ?? .none
            },
            set: { newLevel in
                let currentLevel = FamilyPermissions.storedVisibilityLevel(
                    for: currentTarget.member, in: model.familyVisibility) ?? .none
                guard newLevel != currentLevel else { return }
                Task { await model.setFamilyVisibility(member: currentTarget.member, level: newLevel) }
            }
        )
    }

    private var monitoredBinding: Binding<Bool> {
        Binding(
            get: { visibilityState.monitored },
            set: { newValue in
                guard newValue != visibilityState.monitored else { return }
                Task { await model.setFamilyMonitored(member: currentTarget.member, monitored: newValue) }
            }
        )
    }

    private var displayName: String {
        if let name = currentTarget.name, !name.isEmpty { return name }
        return model.userName(forPubkeyHex: target.member)
    }
}

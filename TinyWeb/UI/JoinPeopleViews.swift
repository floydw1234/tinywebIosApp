import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

/// The pre-enrollment gate: getting into the family. Nobody
/// types a code: every code moves by camera. This fills the
/// screen before enrollment (and while waiting to be let in);
/// it is never a tab.
struct EnrollmentGateView: View {
    @ObservedObject var model: AppModel
    @State private var showEntryScanner = false

    /// The title follows the code that was scanned: a setup
    /// code is setting up a family, not joining one.
    private var gateTitle: String {
        if model.isPending { return "Waiting to join" }
        if let route = model.joining.entryRoute {
            if route.isClan { return "Join the neighborhood" }
            if case .setup = route { return "Set up your family" }
        }
        return "Join your family"
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(spacing: 16) {
                        ErrorBanner(model: model)
                        if model.isPending {
                            PendingCard(model: model)
                            if let home = model.enrolledFamilyToReturnTo {
                                Button {
                                    Task { await model.switchFamily(id: home.id) }
                                } label: {
                                    Text("Back to \(model.householdDisplayName(for: home))")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.glass)
                            }
                        } else if model.joining.entryRoute != nil {
                            NameCard(model: model)
                        } else {
                            EntryCard(model: model, onScan: { showEntryScanner = true })
                            JoinWithLinkCard(model: model)
                            BackupRecoveryCard(model: model)
                        }
                    }
                    .padding()
                }
            }
            .navigationTitle(gateTitle)
            .sheet(isPresented: $showEntryScanner) {
                CodeScannerSheet(
                    title: "Scan a code",
                    onCode: { model.joining.handleScannedEntryCode($0) },
                    onUnavailable: { model.showError($0) }
                )
            }
        }
    }
}

struct EntryCard: View {
    @ObservedObject var model: AppModel
    let onScan: () -> Void

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Scan a code to get started").font(.title3).bold()
                Text("Scan the code inside your family box to set up your family, or scan the invite a parent shows you to join their family.")
                    .font(.subheadline).foregroundStyle(.secondary)
                if let scanMessage = model.joining.scanMessage {
                    Text(scanMessage)
                        .font(.subheadline).foregroundStyle(.red)
                }
                Button {
                    onScan()
                } label: {
                    Label("Scan", systemImage: "qrcode.viewfinder")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
            }
        }
    }
}

struct NameCard: View {
    @ObservedObject var model: AppModel

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                switch model.joining.entryRoute {
                case .setup:
                    Text("Set up your family").font(.title3).bold()
                    Text("This phone will look after your family. You can add everyone else next.")
                        .font(.subheadline).foregroundStyle(.secondary)
                case .clanSetup:
                    Text("Set up the neighborhood").font(.title3).bold()
                    Text("This phone will look after the neighborhood. You can add everyone else next.")
                        .font(.subheadline).foregroundStyle(.secondary)
                case .clanInvite:
                    Text("Join the neighborhood").font(.title3).bold()
                    Text("You scanned a neighborhood invite. Enter your name and this phone will ask to be let in.")
                        .font(.subheadline).foregroundStyle(.secondary)
                case .invite:
                    Text("Join your family").font(.title3).bold()
                    Text("You scanned a parent's invite. Enter your name and this phone will ask that family to let you in.")
                        .font(.subheadline).foregroundStyle(.secondary)
                case nil:
                    EmptyView()
                }
                TextField("Your name", text: Binding(
                        get: { model.joining.displayNameDraft },
                        set: { model.joining.displayNameDraft = $0 }))
                    .textFieldStyle(.roundedBorder)
                if model.joining.asksForSetupCode {
                    TextField("Setup code", text: Binding(
                            get: { model.joining.setupCodeDraft },
                            set: { model.joining.setupCodeDraft = $0 }))
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    Text("Your family box shows this code when it starts.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button {
                    Task { await model.joining.submitScannedEntry() }
                } label: {
                    Text(nameButtonTitle).frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .disabled(model.isLoading
                    || model.joining.displayNameDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                Button {
                    model.joining.clearEntryRoute()
                } label: {
                    Text("Start over").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .disabled(model.isLoading)
            }
        }
    }

    private var nameButtonTitle: String {
        switch model.joining.entryRoute {
        case .setup: return "Set up my family"
        case .clanSetup: return "Set up the neighborhood"
        case .clanInvite: return "Join the neighborhood"
        case .invite: return "Join my family"
        case nil: return "Continue"
        }
    }
}

/// Sheet body for the scanned-code name step in enrolled
/// contexts (Settings, Front Door). The error banner lives
/// inside the sheet: if the submit fails, e.g. the box is
/// unreachable, the error must be visible here, not hidden
/// behind the sheet.
struct NameStepSheet: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
                VStack(spacing: 16) {
                    ErrorBanner(model: model)
                    NameCard(model: model)
                }
                .padding()
            }
        }
    }
}

/// The name step is presented, never left inline at the bottom
/// of a scrolling screen where a scan looks like it did
/// nothing; dismissing the sheet (swipe or Start over) clears
/// the route.
struct NameStepPresentation: ViewModifier {
    @ObservedObject var model: AppModel

    func body(content: Content) -> some View {
        content.sheet(isPresented: Binding(
            get: { model.joining.entryRoute != nil },
            set: { presented in
                if !presented { model.joining.clearEntryRoute() }
            }
        )) {
            NameStepSheet(model: model)
        }
    }
}

extension View {
    /// Presents the scanned-code name step as a sheet whenever
    /// a scan has produced an entry route. Hang this on a view
    /// that does not already carry the scanner sheet.
    func nameStepSheet(model: AppModel) -> some View {
        modifier(NameStepPresentation(model: model))
    }
}

struct PendingCard: View {
    @ObservedObject var model: AppModel

    /// An expired request can never be approved: Start over
    /// replaces Check now as the primary action, so the card is
    /// never a dead end whose only action re-checks a dead request.
    private var needsStartOver: Bool { model.joining.isPendingExpired }

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Waiting to join").font(.title3).bold()
                Text("Waiting for a parent to let you in — keep this screen open.")
                    .font(.subheadline).foregroundStyle(.secondary)
                if let bluetoothMessage = model.joining.presenceAdvertiser.bluetoothState.joinerMessage {
                    Text(bluetoothMessage)
                        .font(.subheadline).foregroundStyle(.red)
                }
                if let advertiserError = model.joining.presenceAdvertiser.lastError {
                    Text(advertiserError)
                        .font(.subheadline).foregroundStyle(.red)
                }
                if needsStartOver {
                    Text("This join request can no longer be used. Start over to make a fresh one.")
                        .font(.subheadline).foregroundStyle(.secondary)
                } else {
                    Text("The parent who showed you the invite will see you appear on their phone while you are together. Keep this open — we will check now and then for you.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                HStack(spacing: 8) {
                    if !needsStartOver {
                        ProgressView()
                    }
                    Text(model.joining.statusText).font(.subheadline)
                }
                if needsStartOver {
                    Button {
                        model.joining.abandonPendingJoin()
                    } label: {
                        Text("Start over").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                } else {
                    Button {
                        Task { await model.joining.checkNow() }
                    } label: {
                        Text("Check now").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glass)
                    Button {
                        model.joining.abandonPendingJoin()
                    } label: {
                        Text("Cancel").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glass)
                }
            }
        }
        .onAppear { model.joining.startJoinerPresence() }
        .onDisappear { model.joining.stopJoinerPresence() }
    }
}

struct ApproveJoinCard: View {
    @ObservedObject var model: AppModel

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Let someone in").font(.title3).bold()
                Text("Ask the person joining to scan this with their app.")
                    .font(.subheadline).foregroundStyle(.secondary)
                if let invitePayload = model.lettingIn.parentInvitePayload {
                    JoinQRCodeView(text: invitePayload, size: 240)
                        .frame(maxWidth: .infinity)
                }
                if let lifetimeText = model.lettingIn.parentInviteLifetimeText {
                    Text(lifetimeText)
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text("When someone nearby wants to join, press Allow by their name to let them in. Their phone needs to stay on its waiting screen.")
                    .font(.subheadline).foregroundStyle(.secondary)
                if let bluetoothMessage = model.lettingIn.presenceScanner.bluetoothState.parentMessage {
                    Text(bluetoothMessage)
                        .font(.subheadline).foregroundStyle(.red)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("What the radio sees")
                        .font(.caption).bold().foregroundStyle(.secondary)
                    Text(model.lettingIn.presenceScanner.bluetoothState.plainLabel)
                        .font(.caption).foregroundStyle(.secondary)
                    if model.lettingIn.presenceScanner.recentEvents.isEmpty {
                        Text("Nothing yet")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        ForEach(model.lettingIn.presenceScanner.recentEvents) { event in
                            HStack(alignment: .top, spacing: 6) {
                                Text(event.timeText)
                                    .font(.caption).foregroundStyle(.secondary)
                                Text(event.text)
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if model.lettingIn.nearbyJoiners.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView()
                        // Unverified sightings are only "nearby":
                        // no name is claimed until identity is
                        // read over GATT and matched.
                        Text(model.lettingIn.nearbyCandidateCount > 0
                            ? "Nearby — checking who this is…"
                            : "Looking for people nearby…")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                } else {
                    ForEach(model.lettingIn.nearbyJoiners) { nearby in
                        NearbyJoinerApprovalRow(model: model, nearby: nearby)
                    }
                }
                if let joiner = model.lettingIn.pendingJoiner {
                    HStack(spacing: 6) {
                        Text("\(joiner.displayName) — \(joiner.deviceLabel)")
                            .font(.headline)
                        ActionDot(shown: true)
                    }
                    Text("is asking to join. When they are next to you, they will appear above — press Allow there to let them in.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    if let expires = joiner.expiresAt {
                        Text("Ask them to hurry — this request expires \(AppModel.formatTime(expires)).")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                if let joinApprovalStatus = model.lettingIn.joinApprovalStatus {
                    Label(joinApprovalStatus, systemImage: "checkmark.circle.fill")
                        .font(.subheadline)
                }
            }
        }
        .onAppear {
            model.lettingIn.startParentInvite()
            model.lettingIn.startNearbyPresenceScan()
            Task { await model.people.loadFamilyPermissions() }
        }
        .onDisappear {
            model.lettingIn.stopParentInvite()
            model.lettingIn.stopNearbyPresenceScan()
        }
    }
}

/// One nearby joiner: role/sponsor pickers and the Allow action.
private struct NearbyJoinerApprovalRow: View {
    @ObservedObject var model: AppModel
    let nearby: NearbyJoiner

    @State private var selectedRole: FamilyRole = .user
    @State private var sponsorMemberId: String?

    private var sponsorCandidates: [FamilyMemberRole] {
        model.people.familyRoles.filter {
            $0.member.caseInsensitiveCompare(nearby.pending.memberPubkey) != .orderedSame
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(nearby.displayName)
                        .foregroundStyle(nearby.band.isWeak ? .secondary : .primary)
                    Text(nearby.band.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Role").font(.subheadline).foregroundStyle(.secondary)
                Picker("Role", selection: $selectedRole) {
                    ForEach(FamilyPermissions.joinApprovalOfferedRoles, id: \.self) { role in
                        Text(role.displayName).tag(role)
                    }
                }
                .pickerStyle(.segmented)
                if model.lettingIn.approvalsCan.may(.approve),
                   !model.lettingIn.approvalsCan.assignableRoles.contains(.superUser) {
                    Text("Only the founder can add a super user.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .onChange(of: selectedRole) { _, newRole in
                if newRole != .fledgling { sponsorMemberId = nil }
            }
            if selectedRole == .fledgling {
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
            if let rowError = model.lettingIn.joinApprovalError(for: nearby) {
                Text(rowError)
                    .font(.subheadline).foregroundStyle(.red)
            }
            Button {
                Task {
                    await model.lettingIn.approveNearbyJoin(
                        nearby, role: selectedRole,
                        fledglingSponsorMemberPubkey: sponsorMemberId)
                }
            } label: {
                HStack {
                    if model.lettingIn.approvingJoinerCode == nearby.pending.approvalKey {
                        ProgressView()
                    }
                    Text("Allow \(nearby.displayName) to join")
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.glassProminent)
            .disabled(
                model.lettingIn.isPresenceApproving
                || !model.lettingIn.approvalsCan.may(.approve)
                || !model.lettingIn.approvalsCan.assignableRoles.contains(selectedRole)
                || (selectedRole == .fledgling && sponsorMemberId == nil))
        }
    }
}

struct EnrollmentStatusCard: View {
    @ObservedObject var model: AppModel
    @State private var showResetConfirm = false

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                Label("You're in", systemImage: "checkmark.seal.fill")
                    .font(.title3).bold()
                if let meta = model.meta {
                    row("Name", meta.displayName)
                    row("This phone", meta.deviceLabel)
                }
                row("Family box", model.configuration.baseURL?.absoluteString
                      ?? TinyWebClientConfiguration.missingBaseURLMessage)
                row("Apps", enabledAppsSummary)
                if model.isLoading { ProgressView() }
                HStack {
                    Button {
                        Task { await model.refreshAll() }
                    } label: { Text("Refresh") }
                        .buttonStyle(.glass)
                    Spacer()
                    Button(role: .destructive) { showResetConfirm = true } label: {
                        Text("Reset")
                    }
                    .buttonStyle(.glass)
                }
            }
        }
        .confirmationDialog(
            "Leave this family on this phone? This phone will forget its sign-in, and you will need to join again to use it here.",
            isPresented: $showResetConfirm, titleVisibility: .visible
        ) {
            Button("Leave this family", role: .destructive) { model.resetEnrollment() }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var enabledAppsSummary: String {
        guard let apps = model.familyConfig.enabledApps else { return "All (unrestricted)" }
        return apps.isEmpty ? "None" : apps.joined(separator: ", ")
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(label).font(.subheadline).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(.subheadline).multilineTextAlignment(.trailing)
        }
    }
}

/// QR code picture for a short string (CoreImage, no extra packages).
struct JoinQRCodeView: View {
    let text: String
    var size: CGFloat = 220

    var body: some View {
        if let image = Self.makeImage(text: text) {
            Image(uiImage: image)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: size, maxHeight: size)
                .accessibilityLabel("Code picture to show the other person")
        } else {
            Text("We could not make the code picture. Try again.")
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private static func makeImage(text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cgImage = CIContext().createCGImage(scaled, from: scaled.extent) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
}

/// People feature (id `people`): who is in the family, plus
/// the cards for letting someone in. GET /users, tap → chat.
struct PeopleView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                VStack(spacing: 0) {
                    ErrorBanner(model: model).padding(.top, 8)
                    ScrollView {
                        VStack(spacing: 16) {
                            EnrollmentStatusCard(model: model)
                            ApproveJoinCard(model: model)
                            peopleCard
                        }
                        .padding()
                    }
                    .refreshable { await model.loadUsers() }
                }
            }
            .navigationTitle("People")
            .task { if model.users.isEmpty { await model.loadUsers() } }
        }
    }

    private var peopleCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Your family").font(.title3).bold()
                if model.users.isEmpty {
                    Text("No one here yet. Pull to refresh, or let someone in above.")
                        .font(.subheadline).foregroundStyle(.secondary)
                } else {
                    ForEach(model.users, id: \.pubkey) { user in
                        if user.pubkey == model.myPubkeyHex {
                            personRow(user, showChevron: false)
                        } else {
                            Button {
                                Task { await model.messages.selectPerson(user) }
                            } label: {
                                personRow(user, showChevron: true)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    private func personRow(_ user: NodeUser, showChevron: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(user.username)
                Text(TinyWebHex.short(user.pubkey))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if user.pubkey == model.myPubkeyHex {
                Text("You").font(.caption).foregroundStyle(.secondary)
            }
            if showChevron {
                Image(systemName: "chevron.right")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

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
        if let route = model.entryRoute, case .setup = route {
            return "Set up your family"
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
                        if model.showsRecoveryBackup {
                            RecoveryBackupCard(model: model)
                        } else if model.isPending {
                            PendingCard(model: model)
                        } else if model.entryRoute != nil {
                            NameCard(model: model)
                        } else {
                            EntryCard(model: model, onScan: { showEntryScanner = true })
                        }
                    }
                    .padding()
                }
            }
            .navigationTitle(gateTitle)
            .sheet(isPresented: $showEntryScanner) {
                CodeScannerSheet(
                    title: "Scan a code",
                    onCode: { model.handleScannedEntryCode($0) },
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
                Text("The person who gave you this app can show you a code, or scan the code inside your family box.")
                    .font(.subheadline).foregroundStyle(.secondary)
                if let scanMessage = model.scanMessage {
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
                switch model.entryRoute {
                case .setup:
                    Text("Set up your family").font(.title3).bold()
                    Text("This phone will look after your family. You can add everyone else next.")
                        .font(.subheadline).foregroundStyle(.secondary)
                case .join:
                    Text("Join your family").font(.title3).bold()
                    Text("Nearly there — we just need your name.")
                        .font(.subheadline).foregroundStyle(.secondary)
                case nil:
                    EmptyView()
                }
                TextField("Your name", text: $model.displayNameDraft)
                    .textFieldStyle(.roundedBorder)
                Button {
                    Task { await model.submitScannedEntry() }
                } label: {
                    Text(nameButtonTitle).frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .disabled(model.isLoading
                    || model.displayNameDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                Button {
                    model.clearEntryRoute()
                } label: {
                    Text("Start over").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .disabled(model.isLoading)
            }
        }
    }

    private var nameButtonTitle: String {
        switch model.entryRoute {
        case .setup: return "Set up my family"
        case .join: return "Join my family"
        case nil: return "Continue"
        }
    }
}

struct RecoveryBackupCard: View {
    @ObservedObject var model: AppModel

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Your family's recovery card").font(.title3).bold()
                Text("Save or print this recovery card and keep it somewhere safe. It is the only way back into your family if this phone is lost.")
                    .font(.subheadline).foregroundStyle(.secondary)
                if let recoverySecretHex = model.recoverySecretHex {
                    Text(AppModel.groupedRecoverySecret(recoverySecretHex))
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                }
                Toggle("I've saved it", isOn: $model.recoverySaveConfirmed)
                Button {
                    Task { await model.continueFromRecoveryBackup() }
                } label: {
                    Text("Continue").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .disabled(!model.canContinueFromRecoveryBackup)
            }
        }
    }
}

struct PendingCard: View {
    @ObservedObject var model: AppModel

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Waiting to join").font(.title3).bold()
                Text("Waiting for a parent nearby to approve you — keep this screen open.")
                    .font(.subheadline).foregroundStyle(.secondary)
                if let bluetoothMessage = model.presenceAdvertiser.bluetoothState.joinerMessage {
                    Text(bluetoothMessage)
                        .font(.subheadline).foregroundStyle(.red)
                }
                if let advertiserError = model.presenceAdvertiser.lastError {
                    Text(advertiserError)
                        .font(.subheadline).foregroundStyle(.red)
                }
                if let joinText = model.joinPayloadString {
                    JoinQRCodeView(text: joinText, size: 240)
                        .frame(maxWidth: .infinity)
                    Text("Show this to a parent")
                        .font(.headline)
                        .frame(maxWidth: .infinity, alignment: .center)
                    Text("A parent scans this with their app to let you in. Keep this open — we will check now and then for you.")
                        .font(.subheadline).foregroundStyle(.secondary)
                } else {
                    Text("Ask to join again to refresh your code, then show the new code to a parent.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                HStack(spacing: 8) {
                    ProgressView()
                    Text(model.statusText).font(.subheadline)
                }
                Button {
                    Task { await model.checkNow() }
                } label: {
                    Text("Check now").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
            }
        }
        .onAppear { model.startJoinerPresence() }
        .onDisappear { model.stopJoinerPresence() }
    }
}

struct InviteCard: View {
    @ObservedObject var model: AppModel

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Invite someone").font(.title3).bold()
                Text("Make a code here, then show it to the person joining. It works once, so make a fresh one for each person.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Button {
                    Task { await model.createInvite() }
                } label: {
                    Text(model.isCreatingInvite ? "Making your code…" : "Make a code to show")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .disabled(model.isCreatingInvite)
                if let inviteText = model.inviteQRString {
                    JoinQRCodeView(text: inviteText, size: 260)
                        .frame(maxWidth: .infinity)
                    Text("Show this to the person joining. They scan it with their app.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct ApproveJoinCard: View {
    @ObservedObject var model: AppModel
    let onScan: () -> Void

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Join requests").font(.title3).bold()
                Text("When someone nearby wants to join, tap their name here to let them in. Their phone needs to stay on its waiting screen.")
                    .font(.subheadline).foregroundStyle(.secondary)
                if let bluetoothMessage = model.presenceScanner.bluetoothState.parentMessage {
                    Text(bluetoothMessage)
                        .font(.subheadline).foregroundStyle(.red)
                }
                if model.nearbyJoiners.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Looking for people nearby…")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                } else {
                    ForEach(model.nearbyJoiners) { nearby in
                        Button {
                            Task { await model.approveNearbyJoin(nearby) }
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(nearby.displayName)
                                        .foregroundStyle(nearby.band.isWeak ? .secondary : .primary)
                                    Text(nearby.band.label)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if model.isPresenceApproving {
                                    ProgressView()
                                } else {
                                    Text("Let them in")
                                        .font(.subheadline)
                                }
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glass)
                        .disabled(model.isPresenceApproving || model.isApprovingJoin)
                    }
                }
                Text("or scan their code")
                    .font(.subheadline).foregroundStyle(.secondary)
                Button {
                    onScan()
                } label: {
                    Label(
                        model.isCheckingJoin ? "Looking…" : "Scan their code",
                        systemImage: "qrcode.viewfinder"
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .disabled(model.isCheckingJoin || model.isApprovingJoin)
                if let joiner = model.pendingJoiner {
                    Text("\(joiner.displayName) — \(joiner.deviceLabel)")
                        .font(.headline)
                    Text("is asking to join. Check this is who you expect, then let them in.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    if let expires = joiner.expiresAt {
                        Text("Ask them to hurry — this request expires \(AppModel.formatTime(expires)).")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    Button {
                        Task { await model.approvePendingJoin() }
                    } label: {
                        Text(model.isApprovingJoin ? "Letting them in…" : "Let them in")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(model.isApprovingJoin)
                }
                if let joinApprovalStatus = model.joinApprovalStatus {
                    Label(joinApprovalStatus, systemImage: "checkmark.circle.fill")
                        .font(.subheadline)
                }
            }
        }
        .onAppear { model.startNearbyPresenceScan() }
        .onDisappear { model.stopNearbyPresenceScan() }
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
                row("Family box", model.configuration.baseURL.absoluteString)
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
    @State private var showJoinerScanner = false

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                VStack(spacing: 0) {
                    ErrorBanner(model: model).padding(.top, 8)
                    ScrollView {
                        VStack(spacing: 16) {
                            if model.showsRecoveryBackup {
                                RecoveryBackupCard(model: model)
                            }
                            EnrollmentStatusCard(model: model)
                            InviteCard(model: model)
                            ApproveJoinCard(model: model, onScan: { showJoinerScanner = true })
                            peopleCard
                        }
                        .padding()
                    }
                    .refreshable { await model.loadUsers() }
                }
            }
            .navigationTitle("People")
            .task { if model.users.isEmpty { await model.loadUsers() } }
            .sheet(isPresented: $showJoinerScanner) {
                CodeScannerSheet(
                    title: "Scan their code",
                    onCode: { value in Task { await model.handleScannedJoinerCode(value) } },
                    onUnavailable: { model.showError($0) }
                )
            }
        }
    }

    private var peopleCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Your family").font(.title3).bold()
                if model.users.isEmpty {
                    Text("No one here yet. Pull to refresh, or invite someone above.")
                        .font(.subheadline).foregroundStyle(.secondary)
                } else {
                    ForEach(model.users, id: \.pubkey) { user in
                        Button {
                            Task { await model.selectPerson(user) }
                        } label: {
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
                                Image(systemName: "chevron.right")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }
}

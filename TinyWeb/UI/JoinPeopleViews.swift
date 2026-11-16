import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

/// Join feature (id `join`): enrollment state machine UI.
struct JoinView: View {
    @ObservedObject var model: AppModel
    @State private var showResetConfirm = false

    var body: some View {
        NavigationStack {
        ZStack {
            AppBackground()
            ScrollView {
                VStack(spacing: 16) {
                    ErrorBanner(model: model)
                    if model.showsRecoveryBackup {
                        recoveryBackupCard
                    } else {
                        switch model.meta?.phase {
                        case .enrolled:
                            enrolledCard
                            approveJoinCard
                        case .pending: pendingCard
                        default:
                            if model.isFreshHousehold {
                                setupCard
                            } else {
                                unenrolledCard
                            }
                        }
                    }
                }
                .padding()
            }
        }
        .navigationTitle("Join")
        .task { await model.loadSetupStatus() }
        }
    }

    private var setupCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Set up a new family").font(.title3).bold()
                Text("This phone will be the parent phone for your family.")
                    .font(.subheadline).foregroundStyle(.secondary)
                TextField("Your name", text: $model.displayNameDraft)
                    .textFieldStyle(.roundedBorder)
                TextField("Label for this phone", text: $model.deviceLabelDraft)
                    .textFieldStyle(.roundedBorder)
                Button {
                    Task { await model.submitFounderSetup() }
                } label: {
                    Text("Set up a new family").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .disabled(model.isLoading
                    || model.displayNameDraft.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    private var recoveryBackupCard: some View {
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

    private var unenrolledCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Join this family").font(.title3).bold()
                Text(model.statusText).font(.subheadline).foregroundStyle(.secondary)
                TextField("Your name", text: $model.displayNameDraft)
                    .textFieldStyle(.roundedBorder)
                TextField("Label for this phone", text: $model.deviceLabelDraft)
                    .textFieldStyle(.roundedBorder)
                Button {
                    Task { await model.createIdentityAndBegin() }
                } label: {
                    Text("Ask to join").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .disabled(model.isLoading
                    || model.displayNameDraft.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    private var pendingCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Pairing code").font(.title3).bold()
                Text(model.pairingCode ?? "—")
                    .font(.system(size: 44, weight: .bold, design: .monospaced))
                if let expires = model.meta?.expiresAt {
                    Text("Expires \(AppModel.formatTime(expires))")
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
                Text("Show the code above to a parent. They can type it into Join requests on their phone to approve you.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }

    private var approveJoinCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Join requests").font(.title3).bold()
                Text("When someone asks to join, type in the code shown on their phone and look them up before you approve.")
                    .font(.subheadline).foregroundStyle(.secondary)
                TextField("Code shown on their phone", text: $model.joinCodeDraft)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onChange(of: model.joinCodeDraft) { _, _ in model.joinCodeDidChange() }
                Button {
                    Task { await model.lookupJoinRequest() }
                } label: {
                    Text(model.isCheckingJoin ? "Looking…" : "Look up")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .disabled(model.isCheckingJoin || model.isApprovingJoin
                    || model.joinCodeDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if let joiner = model.pendingJoiner {
                    Text("\(joiner.displayName) — \(joiner.deviceLabel)")
                        .font(.headline)
                    Text("is asking to join. Check this is who you expect, then approve them.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    if let expires = joiner.expiresAt {
                        Text("Ask them to hurry — this request expires \(AppModel.formatTime(expires)).")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    Button {
                        Task { await model.approvePendingJoin() }
                    } label: {
                        Text(model.isApprovingJoin ? "Approving…" : "Approve")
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
    }

    private var enrolledCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                Label("Enrolled", systemImage: "checkmark.seal.fill")
                    .font(.title3).bold()
                if let meta = model.meta {
                    row("Name", meta.displayName)
                    row("This phone", meta.deviceLabel)
                }
                row("Node", model.configuration.baseURL.absoluteString)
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
            "Reset enrollment? This phone will forget its sign-in, and you will need to join again to use it here.",
            isPresented: $showResetConfirm, titleVisibility: .visible
        ) {
            Button("Reset enrollment", role: .destructive) { model.resetEnrollment() }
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

/// QR code for the join payload (CoreImage, no extra packages).
struct JoinQRCodeView: View {
    let text: String

    var body: some View {
        if let image = Self.makeImage(text: text) {
            Image(uiImage: image)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: 220, maxHeight: 220)
                .accessibilityLabel("Picture a parent can open to see your join info")
        } else {
            Text("Use “Copy join info” below instead.")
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

/// People feature (id `people`): GET /users, tap → chat thread.
struct PeopleView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        NavigationStack {
        ZStack {
            AppBackground()
            VStack(spacing: 0) {
                ErrorBanner(model: model).padding(.top, 8)
                if model.users.isEmpty {
                    ContentUnavailableView(
                        "No People", systemImage: "person.2.slash",
                        description: Text("Enroll and pull to refresh.")
                    )
                } else {
                    List(model.users, id: \.pubkey) { user in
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
                    .scrollContentBackground(.hidden)
                }
            }
        }
        .navigationTitle("People")
        .refreshable { await model.loadUsers() }
        .task { if model.users.isEmpty { await model.loadUsers() } }
        }
    }
}

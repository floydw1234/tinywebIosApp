import SwiftUI
import UniformTypeIdentifiers

/// Backup key section for Settings / the Utility Room (brief
/// BK2): create + save the one encrypted backup file, see the
/// registered state, replace or remove it. Registration alone is
/// never shown as success — the save step comes first.
struct BackupKeyCard: View {
    @ObservedObject var model: AppModel
    @State private var showCreateSheet = false
    @State private var showRemoveConfirm = false

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("Backup key").font(.title3).bold()
                Text("A backup key lets you come back as yourself on a new phone. It is saved as one backup file, locked with a passphrase you choose.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Text("Anyone with this file and its passphrase can become you — keep it somewhere safe and offline.")
                    .font(.subheadline).foregroundStyle(.secondary)

                if model.backup.backupFileSavePending {
                    pendingSaveBlock
                } else if let status = model.backup.backupKeyStatus, status.isRegistered {
                    registeredBlock(status)
                } else if model.backup.backupKeyStatus != nil {
                    Text("No backup key yet.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    createButton(title: "Create a backup key")
                } else if model.backup.isBackupKeyBusy {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Checking…").font(.subheadline).foregroundStyle(.secondary)
                    }
                } else {
                    createButton(title: "Create a backup key")
                }

                if let error = model.backup.backupKeyError {
                    Text(error).font(.subheadline).foregroundStyle(.red)
                    Button("Try again") {
                        Task { await model.backup.loadBackupKeyStatus() }
                    }
                    .font(.subheadline)
                }
            }
        }
        .task { await model.backup.loadBackupKeyStatus() }
        .sheet(isPresented: $showCreateSheet) {
            CreateBackupSheet(model: model)
        }
        .confirmationDialog(
            "Remove your backup key?",
            isPresented: $showRemoveConfirm, titleVisibility: .visible
        ) {
            Button("Remove backup key", role: .destructive) {
                Task { await model.backup.removeBackupKey() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Backup files you already saved can no longer set up a phone. They still hold your keys, so delete every copy. You can make a new backup key any time.")
        }
    }

    private func createButton(title: String) -> some View {
        Button {
            showCreateSheet = true
        } label: {
            Label(title, systemImage: "key.fill").frame(maxWidth: .infinity)
        }
        .buttonStyle(.glassProminent)
        .disabled(model.backup.isBackupKeyBusy)
    }

    @ViewBuilder
    private func registeredBlock(_ status: BackupKeyStatus) -> some View {
        Label("Backup key saved", systemImage: "checkmark.circle.fill")
            .font(.subheadline)
        if let pubkey = status.backup_pubkey {
            Text(TinyWebHex.short(pubkey))
                .font(.caption).foregroundStyle(.secondary)
        }
        if let updated = status.updated_at, updated > 0 {
            Text("Saved \(AppModel.formatTime(updated))")
                .font(.caption).foregroundStyle(.secondary)
        }
        Button {
            showCreateSheet = true
        } label: {
            Label("Replace backup key", systemImage: "arrow.triangle.2.circlepath")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glass)
        .disabled(model.backup.isBackupKeyBusy)
        Text("Replacing makes a fresh backup key. Your old backup file can no longer set up a phone, but it still holds your keys, so delete every copy. Save the new file when asked.")
            .font(.caption).foregroundStyle(.secondary)
        if status.may(.clear) {
            Button(role: .destructive) {
                showRemoveConfirm = true
            } label: {
                Text("Remove").frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .disabled(model.backup.isBackupKeyBusy)
        }
    }

    @ViewBuilder
    private var pendingSaveBlock: some View {
        Label("Almost there — save your backup file", systemImage: "exclamationmark.circle.fill")
            .font(.subheadline).bold()
        Text("Your backup key is not safe until its file is saved. Anyone with this file and its passphrase can become you — keep it somewhere safe and offline.")
            .font(.subheadline).foregroundStyle(.secondary)
        if let url = model.backup.pendingBackupFileURL {
            ShareLink(item: url) {
                Label("Save backup file", systemImage: "square.and.arrow.down")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
        }
        Button {
            Task { await model.backup.confirmBackupFileSaved() }
        } label: {
            Text("I've saved it").frame(maxWidth: .infinity)
        }
        .buttonStyle(.glass)
        Button {
            Task { await model.backup.dismissPendingBackupFile() }
        } label: {
            Text("Save later").frame(maxWidth: .infinity)
        }
        .buttonStyle(.glass)
    }
}

/// Create/replace flow: choose a passphrase, then save the file.
/// The sheet cannot be finished until the save step is confirmed
/// ("I've saved it"); Cancel is always available.
private struct CreateBackupSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var passphrase = ""
    @State private var confirmPassphrase = ""
    @State private var localError: String?

    var body: some View {
        NavigationStack {
            Form {
                if model.backup.backupFileSavePending {
                    Section {
                        Text("Now save your backup file. Anyone with this file and its passphrase can become you — keep it somewhere safe and offline.")
                        if let url = model.backup.pendingBackupFileURL {
                            ShareLink(item: url) {
                                Label("Save backup file", systemImage: "square.and.arrow.down")
                            }
                        }
                        Button("I've saved it") {
                            Task {
                                await model.backup.confirmBackupFileSaved()
                                dismiss()
                            }
                        }
                    }
                } else {
                    Section {
                        SecureField("Passphrase", text: $passphrase)
                        SecureField("Passphrase again", text: $confirmPassphrase)
                    } header: {
                        Text("Lock your backup file")
                    } footer: {
                        Text("Use at least twelve characters, like a few words you will remember. There is no way to open the file without it.")
                    }
                    if let localError {
                        Text(localError).foregroundStyle(.red)
                    }
                    if let error = model.backup.backupKeyError {
                        Text(error).foregroundStyle(.red)
                    }
                    Section {
                        Button {
                            localError = nil
                            guard passphrase == confirmPassphrase else {
                                localError = "Those passphrases don't match. Type the same one twice."
                                return
                            }
                            Task { await model.backup.createBackupKey(passphrase: passphrase) }
                        } label: {
                            HStack {
                                if model.backup.isBackupKeyBusy { ProgressView() }
                                Text("Make my backup key").frame(maxWidth: .infinity)
                            }
                        }
                        .disabled(model.backup.isBackupKeyBusy || passphrase.isEmpty)
                    }
                }
            }
            .navigationTitle("Backup key")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}

/// Recovery entry on the not-enrolled (join) side, next to the
/// existing scan-to-join path. It never traps: Cancel is always
/// available and a failed attempt leaves the phone unenrolled.
struct BackupRecoveryCard: View {
    @ObservedObject var model: AppModel
    @State private var showRecoverySheet = false

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Coming back?").font(.title3).bold()
                Text("If you saved a backup file on your old phone, you can use it here to come back as yourself on this phone.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Button {
                    showRecoverySheet = true
                } label: {
                    Label("Recover with a backup", systemImage: "key.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
            }
        }
        .sheet(isPresented: $showRecoverySheet) {
            BackupRecoverySheet(model: model)
        }
    }
}

/// Pick the backup file, enter its passphrase, recover. Plain
/// errors for a wrong passphrase, a wrong file, or a refusal from
/// the family box; nothing is half-restored.
private struct BackupRecoverySheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var showFilePicker = false
    @State private var pickedFileData: Data?
    @State private var pickedFileName: String?
    @State private var passphrase = ""
    @State private var displayName = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        showFilePicker = true
                    } label: {
                        Label(
                            pickedFileName ?? "Pick your backup file",
                            systemImage: "doc.badge.plus")
                    }
                    TextField("Your name", text: $displayName)
                    SecureField("Backup file passphrase", text: $passphrase)
                } header: {
                    Text("Recover with a backup")
                } footer: {
                    Text("This phone will get a fresh device key, blessed by your backup key, so your family box trusts it as you.")
                }
                if let error = model.backup.backupRecoveryError {
                    Text(error).foregroundStyle(.red)
                }
                Section {
                    Button {
                        guard let pickedFileData else { return }
                        Task {
                            await model.backup.recoverWithBackup(
                                fileData: pickedFileData,
                                passphrase: passphrase,
                                displayName: displayName
                            )
                            if model.backup.backupRecoveryError == nil {
                                dismiss()
                            }
                        }
                    } label: {
                        HStack {
                            if model.backup.isRecoveringWithBackup { ProgressView() }
                            Text("Recover").frame(maxWidth: .infinity)
                        }
                    }
                    .disabled(
                        model.backup.isRecoveringWithBackup
                        || pickedFileData == nil
                        || passphrase.isEmpty
                        || displayName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .navigationTitle("Recover")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .fileImporter(
                isPresented: $showFilePicker,
                allowedContentTypes: [.json],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    pickedFileName = url.lastPathComponent
                    let accessing = url.startAccessingSecurityScopedResource()
                    defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                    pickedFileData = try? Data(contentsOf: url)
                case .failure:
                    pickedFileName = nil
                    pickedFileData = nil
                }
            }
        }
    }
}

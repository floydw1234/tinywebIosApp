import SwiftUI
import UIKit

/// Founder card on the Front Door: remote-add switch, create
/// form, one-time words, and the waiting card. The Front Door loads
/// it, and shows it to whoever the box says may invite.
struct RemoteInviteFounderCard: View {
    @ObservedObject var model: AppModel
    @State private var role: FamilyRole = .user
    @State private var kind: RemoteInviteKind = .resident
    @State private var sponsorHex: String = ""
    @State private var showShare = false

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Invite someone remotely").font(.title3).bold()
                if let error = model.remoteInvites.remoteInviteError {
                    Text(error).font(.subheadline).foregroundStyle(.red)
                }
                if model.remoteInvites.remoteInviteStatus != nil {
                    waitingCard
                } else if let words = model.remoteInvites.remoteInviteWords, let link = model.remoteInvites.remoteInviteLink {
                    wordsCard(words: words, link: link)
                } else {
                    createForm
                }
            }
        }
        .onDisappear { model.remoteInvites.hideRemoteInviteWords() }
    }

    private var createForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Allow remote invites")
                Spacer()
                Toggle("", isOn: Binding(
                    get: { model.remoteInvites.remoteAddEnabled ?? false },
                    set: { newValue in Task { await model.remoteInvites.setRemoteAdd(enabled: newValue) } }
                ))
                .labelsHidden()
                .disabled(model.remoteInvites.isRemoteInviteBusy || !model.remoteInvites.remoteAddCan.may(.change))
            }
            Text(model.remoteInvites.remoteAddEnabled == true
                 ? "Remote invites are on. Someone with the link and the 3 words can join."
                 : "Remote invites are off. Turn this on to invite someone who is not here.")
                .font(.subheadline).foregroundStyle(.secondary)
            if model.remoteInvites.remoteAddEnabled == true {
                Text("Who are you inviting?").font(.subheadline).bold()
                Picker("Role", selection: $role) {
                    Text("Member").tag(FamilyRole.user)
                    Text("Super user").tag(FamilyRole.superUser)
                    Text("Fledgling").tag(FamilyRole.fledgling)
                }
                .pickerStyle(.segmented)
                Picker("Kind", selection: $kind) {
                    ForEach(RemoteInviteKind.allCases, id: \.self) { item in
                        Text(item.displayName).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                if role == .fledgling {
                    Text("Sponsor").font(.subheadline).bold()
                    Picker("Sponsor", selection: $sponsorHex) {
                        Text("Pick a sponsor").tag("")
                        ForEach(model.people.familyRoles) { entry in
                            Text(model.userName(forPubkeyHex: entry.member))
                                .tag(entry.member)
                        }
                    }
                    .pickerStyle(.menu)
                }
                Button {
                    Task {
                        await model.remoteInvites.createRemoteInvite(
                            role: role, kind: kind,
                            sponsorHex: sponsorHex.isEmpty ? nil : sponsorHex)
                    }
                } label: {
                    Text("Create invite").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .disabled(model.remoteInvites.isRemoteInviteBusy
                          || (role == .fledgling && sponsorHex.isEmpty))
            }
        }
    }

    private func wordsCard(words: [String], link: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Tell them these 3 words by voice")
                .font(.headline)
            HStack(spacing: 8) {
                ForEach(Array(words.enumerated()), id: \.offset) { _, word in
                    Text(word)
                        .font(.title2).bold()
                        .padding(.horizontal, 10).padding(.vertical, 8)
                        .background(Color.secondary.opacity(0.15),
                                    in: RoundedRectangle(cornerRadius: 10))
                }
            }
            Text("Tell them by voice, never in the link. The words cannot be shown again after you leave this screen — if lost, cancel and reissue.")
                .font(.subheadline).foregroundStyle(.orange)
            Text("Send them this link by text:")
                .font(.subheadline).bold()
            Text(link).font(.caption).lineLimit(3).textSelection(.enabled)
            HStack {
                Button {
                    UIPasteboard.general.string = link
                } label: { Label("Copy Link", systemImage: "link") }
                .buttonStyle(.glass)
                Button {
                    showShare = true
                } label: { Label("Share", systemImage: "square.and.arrow.up") }
                .buttonStyle(.glass)
            }
            Button {
                model.remoteInvites.hideRemoteInviteWords()
            } label: {
                Text("I have told them — hide words").frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .sheet(isPresented: $showShare) {
                ShareSheet(items: [link])
            }
        }
    }

    private var waitingCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let words = model.remoteInvites.remoteInviteWords {
                wordsCard(words: words, link: model.remoteInvites.remoteInviteLink ?? "")
            } else {
                Text("Waiting for them to join").font(.headline)
                if let status = model.remoteInvites.remoteInviteStatus {
                    if let roleText = status.role {
                        Text("Role: \(FamilyRole(wireValue: roleText)?.displayName ?? roleText)")
                            .font(.subheadline)
                    }
                    if let kindText = status.membership_kind {
                        Text("Kind: \(RemoteInviteKind(rawValue: kindText)?.displayName ?? kindText)")
                            .font(.subheadline)
                    }
                    if let sponsor = status.sponsor, let roleText = status.role,
                       roleText == FamilyRole.fledgling.rawValue {
                        Text("Sponsor: \(model.userName(forPubkeyHex: sponsor))")
                            .font(.subheadline)
                    }
                    if let expires = status.expires_at {
                        Text(expiryText(expiresAt: expires))
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    Text("Wrong-word attempts so far: \(status.failed_attempts) of \(status.failed_attempts_max)")
                        .font(.subheadline)
                }
                if let link = model.remoteInvites.remoteInviteLink {
                    Text(link).font(.caption).lineLimit(3).textSelection(.enabled)
                    HStack {
                        Button {
                            UIPasteboard.general.string = link
                        } label: { Label("Copy Link", systemImage: "link") }
                        .buttonStyle(.glass)
                        Button { showShare = true } label: {
                            Label("Share", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.glass)
                    }
                    .sheet(isPresented: $showShare) { ShareSheet(items: [link]) }
                }
                Button {
                    Task { await model.remoteInvites.refreshRemoteInviteStatus() }
                } label: { Text("Check again").frame(maxWidth: .infinity) }
                .buttonStyle(.glass)
                .disabled(model.remoteInvites.isRemoteInviteBusy)
            }
            Button(role: .destructive) {
                Task { await model.remoteInvites.cancelRemoteInvite() }
            } label: {
                Text("Cancel invite").frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .disabled(model.remoteInvites.isRemoteInviteBusy)
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if Task.isCancelled { break }
                await model.remoteInvites.refreshRemoteInviteStatus()
            }
        }
    }

    private func expiryText(expiresAt: UInt64) -> String {
        let now = UInt64(Date().timeIntervalSince1970)
        if expiresAt <= now { return "This invite has expired." }
        let seconds = expiresAt - now
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        if hours > 0 { return "Expires in \(hours) hours \(minutes) minutes (24 hours from creation)." }
        return "Expires in \(minutes) minutes (24 hours from creation)."
    }
}

private struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Joiner card on the pre-enrollment gate: paste a link, type
/// the 3 words, see the invite preview, then join.
struct RemoteJoinCard: View {
    @ObservedObject var model: AppModel
    @State private var pastedLink: String = ""
    @State private var word1: String = ""
    @State private var word2: String = ""
    @State private var word3: String = ""

    private var words: [String] { [word1, word2, word3] }
    private var wordsComplete: Bool {
        words.allSatisfy { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Join with a link").font(.title3).bold()
                Text("Paste the invite link you were sent, then type the 3 words you were told by voice.")
                    .font(.subheadline).foregroundStyle(.secondary)
                if model.joining.remoteJoinLink == nil {
                    TextField("Paste the invite link", text: $pastedLink)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button {
                        model.joining.handleRemoteInviteText(pastedLink)
                    } label: {
                        Text("Use this link").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(pastedLink.trimmingCharacters(in: .whitespaces).isEmpty)
                } else {
                    Text("Type the 3 words").font(.subheadline).bold()
                    HStack(spacing: 8) {
                        wordField($word1)
                        wordField($word2)
                        wordField($word3)
                    }
                    if let preview = model.joining.remoteJoinPreview {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("This invite is for:")
                                .font(.subheadline).bold()
                            Text("Role: \(FamilyRole(wireValue: preview.role)?.displayName ?? preview.role)")
                                .font(.subheadline)
                            Text("Kind: \(RemoteInviteKind(rawValue: preview.membership_kind)?.displayName ?? preview.membership_kind)")
                                .font(.subheadline)
                            Text("Household: \(preview.household_id)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(10)
                        .background(Color.secondary.opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 10))
                    } else if model.joining.remoteJoinPreviewFailed {
                        Text("We could not read this invite with those words. You can still try joining — the family box will check the words.")
                            .font(.subheadline).foregroundStyle(.orange)
                    }
                    Button {
                        model.joining.previewRemoteJoin(words: words)
                    } label: {
                        Text("Check invite").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glass)
                    .disabled(!wordsComplete)
                    TextField("Your name", text: Binding(
                        get: { model.joining.displayNameDraft },
                        set: { model.joining.displayNameDraft = $0 }))
                        .textFieldStyle(.roundedBorder)
                    if let error = model.joining.remoteJoinError {
                        Text(error).font(.subheadline).foregroundStyle(.red)
                    }
                    Button {
                        Task {
                            await model.joining.submitRemoteRedeem(
                                words: words, displayName: model.joining.displayNameDraft)
                        }
                    } label: {
                        Text("Join").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(model.isLoading || !wordsComplete
                              || model.joining.displayNameDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button {
                        model.joining.clearRemoteJoin()
                        pastedLink = ""; word1 = ""; word2 = ""; word3 = ""
                    } label: {
                        Text("Start over").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glass)
                }
                if model.joining.remoteJoinLink == nil, let error = model.joining.remoteJoinError {
                    Text(error).font(.subheadline).foregroundStyle(.red)
                }
            }
        }
    }

    private func wordField(_ binding: Binding<String>) -> some View {
        TextField("word", text: binding)
            .textFieldStyle(.roundedBorder)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
    }
}

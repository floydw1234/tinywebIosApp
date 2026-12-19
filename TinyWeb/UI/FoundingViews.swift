import SwiftUI

// MARK: - Front Door (home founder)

struct FoundNeighborhoodCard: View {
    @ObservedObject var model: AppModel
    @State private var neighborhoodName = ""
    @State private var familyName = ""

    private var familyNeedsName: Bool {
        model.familyConfig.trimmedHouseholdName == nil
    }

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Start a neighborhood").font(.title3).bold()
                Text("Your family becomes the founding family of the new neighborhood.")
                    .font(.subheadline).foregroundStyle(.secondary)
                if familyNeedsName {
                    Text("Your family needs a name first. Give it a name here — we save it to your box, then start the neighborhood.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    TextField("Your family name", text: $familyName)
                        .textInputAutocapitalization(.words)
                }
                TextField("Neighborhood name", text: $neighborhoodName)
                    .textInputAutocapitalization(.words)
                if let err = model.foundingError {
                    Text(err).font(.footnote).foregroundStyle(.red)
                }
                if let note = model.foundingNotice {
                    Text(note).font(.footnote).foregroundStyle(.secondary)
                }
                Button {
                    Task {
                        await model.foundNeighborhood(
                            named: neighborhoodName,
                            familyName: familyName.isEmpty ? nil : familyName)
                    }
                } label: {
                    Label("Found neighborhood", systemImage: "building.2")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .disabled(model.isFoundingBusy
                            || neighborhoodName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || (familyNeedsName
                                && familyName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
        }
    }
}

/// Invites a family into one neighborhood: `model` is that
/// neighborhood's, at its own door and at the family's.
struct NeighborhoodInviteCard: View {
    @ObservedObject var model: AppModel
    @State private var targetURL = ""

    private var title: String {
        guard let name = model.neighborhoodName ?? model.neighborhood?.neighborhoodName
        else { return "Invite a family" }
        return "Invite a family to \(name)"
    }

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text(title).font(.title3).bold()
                Text("Enter their box address. That is the only thing we ask for: the invite goes to their Front Door, and their family answers from their own box.")
                    .font(.subheadline).foregroundStyle(.secondary)
                TextField("Their box URL", text: $targetURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if let transport = model.lastInviteTransportMessage {
                    Text(transport).font(.footnote).foregroundStyle(.secondary)
                }
                if let words = model.foundingInviteWords, let link = model.foundingInviteLink {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Share these three words:").font(.subheadline).bold()
                        Text(words.joined(separator: " "))
                            .font(.body.monospaced())
                        Text("And this link:").font(.subheadline).bold()
                        Text(link).font(.caption).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                if let err = model.foundingError {
                    Text(err).font(.footnote).foregroundStyle(.red)
                }
                if let note = model.foundingNotice {
                    Text(note).font(.footnote).foregroundStyle(.secondary)
                }
                Button {
                    Task {
                        await model.inviteFamilyToNeighborhood(
                            targetBoxURL: targetURL)
                    }
                } label: {
                    Label("Send invite by box address", systemImage: "paperplane")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .disabled(model.isFoundingBusy
                            || targetURL.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .onAppear {
            if targetURL.isEmpty { targetURL = model.inviteTargetBoxURL }
        }
    }
}

/// The invite card for one neighborhood, once that neighborhood says
/// this person may invite families to it.
struct NeighborhoodInviteIfAllowed: View {
    @ObservedObject var hood: AppModel

    var body: some View {
        if hood.neighborhoodCan.may(.approveFamilies) {
            NeighborhoodInviteCard(model: hood)
        }
    }
}

struct FrontDoorInboxCard: View {
    @ObservedObject var model: AppModel
    let viewModel: FrontDoorInboxViewModel

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Founder inbox").font(.title3).bold()
                Text("Pending neighborhood joins for your family.")
                    .font(.subheadline).foregroundStyle(.secondary)
                if let err = model.frontDoorInboxError {
                    Text(err).font(.footnote).foregroundStyle(.red)
                }
                if viewModel.incoming.isEmpty && viewModel.outgoing.isEmpty {
                    Text("No invitations yet.").font(.subheadline).foregroundStyle(.secondary)
                }
                ForEach(viewModel.incoming) { invite in
                    inboxRow(invite, incoming: true)
                }
                if !viewModel.outgoing.isEmpty {
                    Text("Sent").font(.headline).padding(.top, 4)
                    ForEach(viewModel.outgoing) { invite in
                        inboxRow(invite, incoming: false)
                    }
                }
                TextField("Received founding invite link", text: $model.redeemFoundingLink)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Three words from the invite", text: $model.redeemFoundingWords)
                Button("Add invite to inbox") {
                    Task { await model.redeemFoundingInviteWords() }
                }
                .disabled(model.isFoundingBusy)
            }
        }
    }

    @ViewBuilder
    private func inboxRow(_ invite: FrontDoorInvite, incoming: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(invite.neighborhood_name).font(.headline)
            if let founding = invite.member_families?.first?.household_name {
                Text("Founding family: \(founding)").font(.caption).foregroundStyle(.secondary)
            }
            if let members = invite.member_families, members.count > 1 {
                Text("Member families: \(members.map(\.household_name).joined(separator: ", "))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let status = invite.status {
                Text("Status: \(status)").font(.caption)
            }
            if incoming {
                HStack {
                    Button("Accept") {
                        Task { await model.acceptFrontDoorInvite(invite) }
                    }
                    .buttonStyle(.glassProminent)
                    Button("Decline", role: .destructive) {
                        Task { await model.declineFrontDoorInvite(invite) }
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Neighborhood membership

struct NeighborhoodMembersCard: View {
    @ObservedObject var model: AppModel
    @State private var showForgetConfirmation = false

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("Member families").font(.title3).bold()
                if let err = model.neighborhoodMembersError {
                    Text(err).font(.footnote).foregroundStyle(.red)
                }
                if let note = model.neighborhoodMembersNotice {
                    Text(note).font(.footnote).foregroundStyle(.secondary)
                }
                if model.neighborhoodMembers.isEmpty {
                    Text("No families on the member list yet.").font(.subheadline).foregroundStyle(.secondary)
                } else {
                    ForEach(model.neighborhoodMembers) { row in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.household_name).font(.headline)
                                Text(row.status).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if row.may(.remove),
                               row.household_founder_pubkey != model.myPubkeyHex,
                               row.status == "active" || row.status == "pending" {
                                Button("Remove", role: .destructive) {
                                    Task { await model.removeNeighborhoodFamily(row) }
                                }
                            }
                        }
                    }
                }
                if model.canWithdrawFromNeighborhood {
                    Button("Withdraw our family") {
                        Task { await model.withdrawFromNeighborhood() }
                    }
                    .buttonStyle(.glass)
                }
                // Local forget: always offered while a neighborhood
                // is displayed, even when the box no longer lists
                // this family (then Withdraw never appears). It
                // removes the neighborhood from this phone only;
                // no box answer is needed for it to work.
                if model.canForgetNeighborhoodLocally {
                    Button(model.forgetNeighborhoodButtonTitle, role: .destructive) {
                        showForgetConfirmation = true
                    }
                    .buttonStyle(.glass)
                    .confirmationDialog(
                        model.forgetNeighborhoodButtonTitle,
                        isPresented: $showForgetConfirmation,
                        titleVisibility: .visible
                    ) {
                        Button(model.forgetNeighborhoodButtonTitle, role: .destructive) {
                            Task { await model.forgetNeighborhoodLocally() }
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("This removes the neighborhood from this phone only. Other families keep their neighborhood, and you can join again if you are invited.")
                    }
                }
                if model.neighborhoodCan.may(.approveFamilies) {
                    NeighborhoodInviteCard(model: model)
                }
            }
        }
        .task { await model.loadNeighborhoodMembers() }
    }
}
import SwiftUI

// MARK: - Front Door (home founder)

struct FoundNeighborhoodCard: View {
    @ObservedObject var model: AppModel
    @State private var neighborhoodName = ""

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Start a neighborhood").font(.title3).bold()
                Text("Your family starts the neighborhood and becomes its founding family. Other families join from their own boxes, and the neighborhood is shared across all of them.")
                    .font(.subheadline).foregroundStyle(.secondary)
                TextField("Neighborhood name", text: $neighborhoodName)
                    .textInputAutocapitalization(.words)
                if let err = model.foundingError {
                    Text(err).font(.footnote).foregroundStyle(.red)
                }
                if let note = model.foundingNotice {
                    Text(note).font(.footnote).foregroundStyle(.secondary)
                }
                Button {
                    Task { await model.foundNeighborhood(named: neighborhoodName) }
                } label: {
                    Label("Found neighborhood", systemImage: "building.2")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .disabled(model.isFoundingBusy || neighborhoodName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }
}

struct NeighborhoodInviteCard: View {
    @ObservedObject var model: AppModel
    @State private var targetURL = ""
    @State private var invitedFounder = ""
    @State private var invitedName = ""

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Invite a family").font(.title3).bold()
                Text("Enter their box address. Their founder key and household name are optional: when blank, the box learns the founder from their box. We admit them on the neighborhood roster, then deliver the invite to their Front Door.")
                    .font(.subheadline).foregroundStyle(.secondary)
                TextField("Their box URL", text: $targetURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Their founder public key (hex, optional)", text: $invitedFounder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Their household name (optional)", text: $invitedName)
                    .textInputAutocapitalization(.words)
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
                            targetBoxURL: targetURL,
                            invitedFounderHex: invitedFounder
                                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                            invitedHouseholdName: invitedName)
                    }
                } label: {
                    Label("Send neighborhood invite", systemImage: "paperplane")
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
                TextField("Three words (words transport redeem)", text: $model.redeemFoundingWords)
                Button("Redeem words into inbox") {
                    Task { await model.redeemFoundingInviteWords() }
                }
                .disabled(model.isFoundingBusy)
            }
        }
        .task { await model.loadFrontDoorInbox() }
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
                    Text("No households on the roster yet.").font(.subheadline).foregroundStyle(.secondary)
                } else {
                    ForEach(model.neighborhoodMembers) { row in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.household_name).font(.headline)
                                Text(row.status).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if model.isNeighborhoodFounder,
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
                if model.isNeighborhoodFounder {
                    NeighborhoodInviteCard(model: model)
                }
            }
        }
        .task { await model.loadNeighborhoodMembers() }
    }
}
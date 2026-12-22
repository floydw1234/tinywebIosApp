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
                if let err = model.frontDoor.foundingError {
                    Text(err).font(.footnote).foregroundStyle(.red)
                }
                if let note = model.frontDoor.foundingNotice {
                    Text(note).font(.footnote).foregroundStyle(.secondary)
                }
                Button {
                    Task {
                        await model.frontDoor.foundNeighborhood(
                            named: neighborhoodName,
                            familyName: familyName.isEmpty ? nil : familyName)
                    }
                } label: {
                    Label("Found neighborhood", systemImage: "building.2")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .disabled(model.frontDoor.isFoundingBusy
                            || neighborhoodName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || (familyNeedsName
                                && familyName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
        }
    }
}

/// Invites a family into one neighborhood, at its own door and at the
/// family's.
struct NeighborhoodInviteCard: View {
    @ObservedObject var hood: NeighborhoodModel
    @State private var targetURL = ""

    private var title: String {
        guard let name = hood.neighborhoodName ?? hood.membership.neighborhoodName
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
                if let transport = hood.lastInviteTransportMessage {
                    Text(transport).font(.footnote).foregroundStyle(.secondary)
                }
                if let words = hood.foundingInviteWords, let link = hood.foundingInviteLink {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Share these three words:").font(.subheadline).bold()
                        Text(words.joined(separator: " "))
                            .font(.body.monospaced())
                        Text("And this link:").font(.subheadline).bold()
                        Text(link).font(.caption).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                if let err = hood.foundingError {
                    Text(err).font(.footnote).foregroundStyle(.red)
                }
                if let note = hood.foundingNotice {
                    Text(note).font(.footnote).foregroundStyle(.secondary)
                }
                Button {
                    Task {
                        await hood.inviteFamilyToNeighborhood(
                            targetBoxURL: targetURL)
                    }
                } label: {
                    Label("Send invite by box address", systemImage: "paperplane")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .disabled(hood.isFoundingBusy
                            || targetURL.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }
}

/// The invite card for one neighborhood, once that neighborhood says
/// this person may invite families to it. The invite gate's single
/// owner is `NeighborhoodMembersViewState.make` (via
/// `hood.membersViewState(for: .frontDoor).canInvite`); this view
/// reads that gate and does not re-implement it.
struct NeighborhoodInviteIfAllowed: View {
    @ObservedObject var hood: NeighborhoodModel

    var body: some View {
        if hood.membersViewState(for: .frontDoor).canInvite {
            NeighborhoodInviteCard(hood: hood)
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
                if let err = model.frontDoor.frontDoorInboxError {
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
                TextField("Received founding invite link", text: Binding(
                    get: { model.frontDoor.redeemFoundingLink },
                    set: { model.frontDoor.redeemFoundingLink = $0 }))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Three words from the invite", text: Binding(
                    get: { model.frontDoor.redeemFoundingWords },
                    set: { model.frontDoor.redeemFoundingWords = $0 }))
                Button("Add invite to inbox") {
                    Task { await model.frontDoor.redeemFoundingInviteWords() }
                }
                .disabled(model.frontDoor.isFoundingBusy)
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
            if let status = invite.statusText(received: incoming) {
                Text(status).font(.caption)
            }
            if incoming {
                let answers = InviteAnswers.of(
                    invite, saved: model.activeFamilyNeighborhoodMemberships)
                HStack {
                    if let accept = answers.accept {
                        Button(accept) {
                            Task { await model.frontDoor.acceptFrontDoorInvite(invite) }
                        }
                        .buttonStyle(.glassProminent)
                    }
                    if let decline = answers.decline {
                        Button(decline, role: .destructive) {
                            Task { await model.frontDoor.declineFrontDoorInvite(invite) }
                        }
                    }
                }
            } else if invite.awaitsFounder {
                Button("Approve \(invite.invited_household_name ?? "this family")") {
                    Task { await model.frontDoor.approveFamily(invite) }
                }
                .buttonStyle(.glassProminent)
                .disabled(model.frontDoor.isFoundingBusy)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Neighborhood membership

/// Read-only member list for the neighborhood home: who is in the
/// neighborhood, and nothing to manage. Invite, remove, withdraw
/// and dissolve/forget live at the Front Door
/// (`NeighborhoodMembersCard`); the gates are owned by
/// `NeighborhoodMembersViewState`, not by this view.
struct NeighborhoodMemberListCard: View {
    @ObservedObject var hood: NeighborhoodModel

    private var state: NeighborhoodMembersViewState {
        hood.membersViewState(for: .neighborhoodHome)
    }

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("Member families").font(.title3).bold()
                if let err = hood.neighborhoodMembersError {
                    Text(err).font(.footnote).foregroundStyle(.red)
                }
                if state.members.isEmpty {
                    Text("No families on the member list yet.").font(.subheadline).foregroundStyle(.secondary)
                } else {
                    ForEach(state.members) { row in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.household_name).font(.headline)
                            Text(row.status).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .task { await hood.loadNeighborhoodMembers() }
    }
}

/// Member-family management at the Front Door: the same member
/// list, plus invite, remove, withdraw and dissolve/forget wired
/// to the existing `NeighborhoodModel` actions. Which controls
/// appear comes from `NeighborhoodMembersViewState` for the
/// `.frontDoor` surface — no gate is re-implemented here.
struct NeighborhoodMembersCard: View {
    @ObservedObject var hood: NeighborhoodModel
    @State private var showForgetConfirmation = false

    private var state: NeighborhoodMembersViewState {
        hood.membersViewState(for: .frontDoor)
    }

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("Member families").font(.title3).bold()
                if let err = hood.neighborhoodMembersError {
                    Text(err).font(.footnote).foregroundStyle(.red)
                }
                if let note = hood.neighborhoodMembersNotice {
                    Text(note).font(.footnote).foregroundStyle(.secondary)
                }
                if state.members.isEmpty {
                    Text("No families on the member list yet.").font(.subheadline).foregroundStyle(.secondary)
                } else {
                    ForEach(state.members) { row in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.household_name).font(.headline)
                                Text(row.status).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if state.canRemove(row) {
                                Button("Remove", role: .destructive) {
                                    Task { await hood.removeNeighborhoodFamily(row) }
                                }
                            }
                        }
                    }
                }
                if state.canWithdraw {
                    Button("Withdraw our family") {
                        Task { await hood.withdrawFromNeighborhood() }
                    }
                    .buttonStyle(.glass)
                }
                // Local forget: always offered at the Front Door,
                // even when the box no longer lists this family
                // (then Withdraw never appears). It removes the
                // neighborhood from this phone only; no box answer
                // is needed for it to work.
                if let forgetTitle = state.forgetButtonTitle {
                    Button(forgetTitle, role: .destructive) {
                        showForgetConfirmation = true
                    }
                    .buttonStyle(.glass)
                    .confirmationDialog(
                        forgetTitle,
                        isPresented: $showForgetConfirmation,
                        titleVisibility: .visible
                    ) {
                        Button(forgetTitle, role: .destructive) {
                            Task { await hood.forgetNeighborhoodLocally() }
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("This removes the neighborhood from this phone only. Other families keep their neighborhood, and you can join again if you are invited.")
                    }
                }
                if state.canInvite {
                    NeighborhoodInviteCard(hood: hood)
                }
            }
        }
        .task { await hood.loadNeighborhoodMembers() }
    }
}
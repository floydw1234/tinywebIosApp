import SwiftUI

/// A neighborhood's dot in More. It watches the neighborhood's own
/// model, whose changes the family's model does not announce.
struct NeighborhoodActionDot: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ActionDot(shown: model.needsAction(in: .kitchen))
    }
}

/// Something happened in another family; gone once it is opened.
struct FamilyNewsDot: View {
    let shown: Bool

    var body: some View {
        if shown {
            Circle()
                .fill(Color.red)
                .frame(width: 11, height: 11)
                .accessibilityElement()
                .accessibilityLabel("Something new")
        }
    }
}

/// Something here waits for you; gone once it is done.
struct ActionDot: View {
    let shown: Bool

    var body: some View {
        if shown {
            Circle()
                .fill(Color.orange)
                .frame(width: 11, height: 11)
                .accessibilityElement()
                .accessibilityLabel("Waiting for you")
        }
    }
}

/// One announcement, until it is closed or its time is up.
struct AnnouncementBanner: View {
    let announcement: NodeAnnouncement
    let authorName: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "megaphone.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 4) {
                Text(authorName).font(.caption).bold()
                Text(announcement.text).font(.subheadline)
            }
            Spacer(minLength: 0)
            Button(action: onDismiss) {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss announcement")
        }
        .padding(12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }
}

/// Composer for an announcement, for whoever the box lets post one.
struct IntercomSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var showFor = AnnouncementLifetime.standard

    var body: some View {
        NavigationStack {
            Form {
                Section(model.isClanFamily
                    ? "Everyone in the neighborhood will see this on its first page."
                    : "Everyone in the family will see this at the top of Chats.") {
                    TextField("Announcement", text: $draft, axis: .vertical)
                        .lineLimit(2...6)
                }
                Section("Show it for") {
                    Picker("Show it for", selection: $showFor) {
                        ForEach(AnnouncementLifetime.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                if let notice = model.intercom.intercomNotice {
                    Text(notice).font(.footnote).foregroundStyle(.red)
                }
            }
            .navigationTitle("Announcement")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") {
                        let text = draft
                        Task {
                            await model.intercom.postAnnouncement(text: text, showFor: showFor)
                            if model.intercom.intercomNotice == nil { dismiss() }
                        }
                    }
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

/// Red count pill on a row or card; hidden when there is nothing new.
struct RoomBadge: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Text("\(count)")
                .font(.caption2).bold()
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.red, in: Capsule())
                .padding(6)
                .accessibilityLabel("\(count) new")
        }
    }
}

/// The chore chart: every chore with its kid,
/// its repeat and its state in plain words, plus the one right
/// action for whoever is looking — the assigned kid marks done,
/// a parent confirms / sends back / deletes, everyone else just
/// reads the chart. A failed fetch says so here instead of
/// showing an empty chart.
struct ChoreChartCard: View {
    @ObservedObject var model: AppModel
    @State private var showAddChore = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            WordsRow {
                Label("Chores", systemImage: "checklist")
                    .font(.subheadline).bold()
                if model.choreChart.choresCan.may(.manage) {
                    Button {
                        showAddChore = true
                    } label: {
                        Label("Add a chore", systemImage: "plus")
                            .font(.subheadline)
                    }
                    .buttonStyle(.plain)
                }
            }
            if let notice = model.choreChart.choreNotice {
                Text(notice).font(.footnote).foregroundStyle(.red)
            }
            if let error = model.choreChart.choresError, model.choreChart.chores.isEmpty {
                Text("Chores couldn't load: \(error)")
                    .font(.subheadline).foregroundStyle(.red)
            } else if model.choreChart.chores.isEmpty {
                Text("No chores yet.")
                    .font(.subheadline).foregroundStyle(.secondary)
            } else {
                if let error = model.choreChart.choresError {
                    Text("Couldn't refresh the chores: \(error)")
                        .font(.footnote).foregroundStyle(.red)
                }
                ForEach(model.choreChart.chores) { chore in
                    ChoreRow(model: model, chore: chore)
                    if chore.id != model.choreChart.chores.last?.id {
                        Divider()
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
        .padding(.horizontal)
        .padding(.top, 10)
        .padding(.bottom, 6)
        .sheet(isPresented: $showAddChore) {
            AddChoreSheet(model: model)
        }
    }
}

/// One chore on the chart, with the action the viewer may take.
struct ChoreRow: View {
    @ObservedObject var model: AppModel
    let chore: NodeChore

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(chore.title).font(.subheadline).bold()
                ActionDot(shown: model.choreChart.needsMyConfirming(chore))
                Spacer()
                if model.choreChart.choresCan.may(.manage) {
                    Button {
                        Task { await model.choreChart.deleteChore(chore) }
                    } label: {
                        Image(systemName: "trash")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Delete \(chore.title)")
                }
            }
            Text(detailLine)
                .font(.caption).foregroundStyle(.secondary)
            WrappingRow {
                if chore.may(.markDone), chore.state == "open" {
                    Button("Mark done") {
                        Task { await model.choreChart.markChoreDone(chore) }
                    }
                    .buttonStyle(.glass)
                    .font(.subheadline)
                }
                if model.choreChart.needsMyConfirming(chore) {
                    Button("Confirm") {
                        Task { await model.choreChart.confirmChore(chore) }
                    }
                    .buttonStyle(.glassProminent)
                    .font(.subheadline)
                    Button("Send back") {
                        Task { await model.choreChart.reopenChore(chore) }
                    }
                    .buttonStyle(.glass)
                    .font(.subheadline)
                }
            }
        }
        .padding(.vertical, 2)
    }

    /// "Sam · to do · every day" — the repeat shows only when
    /// the chore actually repeats.
    private var detailLine: String {
        var parts = [
            model.userName(forPubkeyHex: chore.kid_pubkey),
            chore.stateLabel,
        ]
        if let repeatLabel = chore.repeatKind.chartLabel {
            parts.append(repeatLabel)
        }
        return parts.joined(separator: " · ")
    }
}

/// Parent-only composer for a new chore: a title, one kid, and
/// how often it repeats. Mirrors the announcement composer — the
/// sheet stays open and shows `choreNotice` when the box says no.
struct AddChoreSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var kidPubkeyHex = ""
    @State private var repeatKind: ChoreRepeat = .none

    var body: some View {
        NavigationStack {
            Form {
                Section("Chore") {
                    TextField("Title", text: $title)
                }
                Section("Who is it for?") {
                    if model.users.isEmpty {
                        Text("No family members to choose from yet.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    } else {
                        Picker("Kid", selection: $kidPubkeyHex) {
                            ForEach(model.users, id: \.pubkey) { user in
                                Text(user.username).tag(user.pubkey)
                            }
                        }
                    }
                }
                Section("How often?") {
                    Picker("Repeat", selection: $repeatKind) {
                        ForEach(ChoreRepeat.allCases, id: \.self) { kind in
                            Text(kind.pickerLabel).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                if let notice = model.choreChart.choreNotice {
                    Text(notice).font(.footnote).foregroundStyle(.red)
                }
            }
            .navigationTitle("Add a chore")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        let choreTitle = title
                        let kid = kidPubkeyHex
                        let kind = repeatKind
                        Task {
                            await model.choreChart.createChore(
                                title: choreTitle, kidPubkeyHex: kid,
                                repeatKind: kind)
                            if model.choreChart.choreNotice == nil { dismiss() }
                        }
                    }
                    .disabled(
                        title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || kidPubkeyHex.isEmpty
                    )
                }
            }
            .onAppear {
                model.choreChart.choreNotice = nil
                if kidPubkeyHex.isEmpty {
                    kidPubkeyHex = model.users.first?.pubkey ?? ""
                }
            }
        }
    }
}

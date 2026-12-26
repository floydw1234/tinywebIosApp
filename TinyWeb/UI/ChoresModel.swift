import Combine
import Foundation

/// The family's chore chart.
@MainActor
public final class ChoresModel: ObservableObject, FeatureModel {
    weak var featureHost: (any FeatureHost)?

    @Published public private(set) var choresCan = Capabilities.nothing
    /// The folded chart from `GET /chores`, in the box's order.
    @Published public private(set) var chores: [NodeChore] = []
    /// Last chore-chart fetch failure, shown on the chart itself;
    /// known-good chores are kept on failure so a transient outage
    /// never renders as an empty chart.
    @Published public private(set) var choresError: String?
    /// Plain failure for the last chore action (add, mark done,
    /// confirm, send back, delete), shown on the chart; nil when
    /// the last action the person took went through.
    @Published public var choreNotice: String?

    /// What the box just said, read again on the side.
    func take(_ read: Listed<NodeChore>) {
        chores = read.rows
        choresCan = read.can
    }

    /// Fetches `GET /chores`. A failure keeps the last-good chart
    /// and records `choresError` — the chart must show itself
    /// unavailable in plain words, never as "no chores".
    public func loadChores(quietly: Bool = false) async {
        guard !isClanFamily else { return } // house-only route
        guard let client = signedClient else { return }
        do {
            let fetched = try await client.getChores()
            guard client === signedClient else { return }
            chores = fetched.rows
            choresCan = fetched.can
            choresError = nil
        } catch {
            guard client === signedClient else { return }
            guard !quietly else { return }
            choresError = FriendlyError.message(for: error)
            RefreshStepContext.record(error: error, message: nil)
        }
    }

    /// A chore someone says is done, for this person to confirm.
    public func needsMyConfirming(_ chore: NodeChore) -> Bool {
        choresCan.may(.manage) && chore.state == "awaiting_confirmation"
    }

    /// Adds a chore for one kid. The box says who may; a refusal
    /// lands in `choreNotice` in plain words.
    public func createChore(title: String, kidPubkeyHex: String, repeatKind: ChoreRepeat) async {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            choreNotice = "Give the chore a name first."
            return
        }
        guard !kidPubkeyHex.isEmpty else {
            choreNotice = "Choose who the chore is for."
            return
        }
        choreNotice = nil
        await request(failing: { choreNotice = FriendlyError.message(for: $0) }) { client in
            let identity = try activeIdentity()
            let bytes = try Chores.buildDefinitionEnvelope(
                title: trimmed, kidPubkeyHex: kidPubkeyHex,
                repeatKind: repeatKind, identity: identity)
            try await client.submitChoreDefinition(bytes)
            await loadChores()
        }
    }

    /// The assigned kid says the chore is done; a parent checks it.
    public func markChoreDone(_ chore: NodeChore) async {
        await postChoreUpdate(chore, action: .markDone)
    }

    /// A parent confirms a chore that is waiting to be checked.
    public func confirmChore(_ chore: NodeChore) async {
        await postChoreUpdate(chore, action: .confirm)
    }

    /// A parent sends a chore back to "to do".
    public func reopenChore(_ chore: NodeChore) async {
        await postChoreUpdate(chore, action: .reopen)
    }

    /// A parent takes a chore off the chart.
    public func deleteChore(_ chore: NodeChore) async {
        await postChoreUpdate(chore, action: .delete)
    }

    /// Posts one type-182 update and refreshes the chart. Any
    /// refusal surfaces here in the box's words.
    private func postChoreUpdate(_ chore: NodeChore, action: ChoreUpdateAction) async {
        choreNotice = nil
        await request(failing: { choreNotice = FriendlyError.message(for: $0) }) { client in
            let identity = try activeIdentity()
            let bytes = try Chores.buildUpdateEnvelope(
                choreId: chore.chore_id, action: action, identity: identity)
            try await client.submitChoreUpdate(bytes)
            await loadChores()
        }
    }
}

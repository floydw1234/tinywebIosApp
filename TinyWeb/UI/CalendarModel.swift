import Combine
import Foundation

/// The family's events and who is coming.
@MainActor
public final class CalendarModel: ObservableObject, FeatureModel {
    weak var featureHost: (any FeatureHost)?

    @Published public private(set) var events: [NodeEvent] = []
    /// Latest RSVP per member for each event, by event id hex.
    @Published public private(set) var rsvpsByEvent: [String: [NodeEventRsvp]] = [:]
    /// Plain-words failure loading or posting RSVPs for one
    /// event, by event id hex; nil when that event last loaded fine.
    @Published public private(set) var rsvpErrorsByEvent: [String: String] = [:]
    /// Event ids whose own RSVP answer is currently being posted.
    @Published public private(set) var rsvpPostingEventIds: Set<String> = []

    /// Loads [now, now+30d]. `quietly` is for the action dots, which
    /// nobody asked for: a failure keeps what was loaded, unsaid.
    /// Without `allAnswers` only new and changed events are asked about,
    /// one request each, and those still waiting for this person, who
    /// may have answered on another phone.
    public func loadEvents(quietly: Bool = false, allAnswers: Bool = true) async {
        guard let client = signedClient else { return }
        let now = Int64(Date().timeIntervalSince1970)
        do {
            let fetched = try await client.getEvents(from: now, to: now + 30 * 86_400)
            guard client === signedClient else { return }
            let known = events
            events = fetched
            if !allAnswers {
                for event in fetched
                where !known.contains(event) || needsMyAnswer(event)
                    || rsvpsByEvent[Self.rsvpKey(forEventId: event.event_id)] == nil {
                    await loadRsvps(forEventId: event.event_id)
                }
                return
            }
        } catch {
            guard client === signedClient else { return }
            if !quietly {
                featureHost?.couldNotLoad(error, "Events") { [weak self] in await self?.loadEvents() }
            }
            return
        }
        await loadRsvpsForLoadedEvents()
    }

    private static func rsvpKey(forEventId eventIdHex: String) -> String {
        eventIdHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Resolved RSVPs (latest per member) already loaded for one event.
    public func rsvps(forEventId eventIdHex: String) -> [NodeEventRsvp] {
        rsvpsByEvent[Self.rsvpKey(forEventId: eventIdHex)] ?? []
    }

    /// Plain-words RSVP failure for one event, if the last load
    /// or post for it failed.
    public func rsvpError(forEventId eventIdHex: String) -> String? {
        rsvpErrorsByEvent[Self.rsvpKey(forEventId: eventIdHex)]
    }

    /// This phone's current answer for one event: "yes", "no",
    /// or nil when there is no response yet.
    public func myRsvpStatus(forEventId eventIdHex: String) -> String? {
        EventRsvps.myStatus(in: rsvps(forEventId: eventIdHex), myMemberHex: myPubkeyHex)
    }

    /// Someone else's event, not over yet, that this person has not
    /// answered. False until the box has said who answered.
    public func needsMyAnswer(_ event: NodeEvent, now: Date = Date()) -> Bool {
        guard let me = myPubkeyHex,
              event.created_by.caseInsensitiveCompare(me) != .orderedSame,
              !event.deleted, TimeInterval(event.end_unix) > now.timeIntervalSince1970,
              rsvpsByEvent[Self.rsvpKey(forEventId: event.event_id)] != nil else { return false }
        return myRsvpStatus(forEventId: event.event_id) == nil
    }

    public func isPostingRsvp(forEventId eventIdHex: String) -> Bool {
        rsvpPostingEventIds.contains(Self.rsvpKey(forEventId: eventIdHex))
    }

    /// Fetches RSVPs for one event and folds them latest-per-member.
    /// A failure is recorded per event, never shown as an empty list.
    public func loadRsvps(forEventId eventIdHex: String) async {
        guard let client = signedClient else { return }
        let key = Self.rsvpKey(forEventId: eventIdHex)
        do {
            let fetched = try await client.getEventRsvps(eventIdHex: key)
            guard client === signedClient else { return }
            rsvpsByEvent[key] = EventRsvps.resolve(fetched)
            rsvpErrorsByEvent[key] = nil
        } catch {
            guard client === signedClient else { return }
            rsvpErrorsByEvent[key] = FriendlyError.message(for: error)
        }
    }

    /// Refreshes RSVPs for every loaded event, one event at a time.
    public func loadRsvpsForLoadedEvents() async {
        for event in events {
            await loadRsvps(forEventId: event.event_id)
        }
    }

    /// `saved` runs once the box has the event, before the calendar is
    /// read again: a failed read is not a failed save.
    public func createEvent(
        fields: Messaging.EventFields, saved: @MainActor () -> Void = {}
    ) async {
        await request { client in
            let identity = try activeIdentity()
            let bytes = try Messaging.buildEventEnvelope(fields: fields, identity: identity)
            try await client.submitEvent(bytes)
            saved()
            await loadEvents()
        }
    }

    /// Saves a new version of an existing event: same id,
    /// creator and creation time, `updatedAt` strictly later
    /// than the stored version. A box refusal (e.g. this phone
    /// is not the creator / a recorded parent of the creator)
    /// surfaces in plain words, never silently.
    public func updateEvent(
        event: NodeEvent, fields: Messaging.EventFields, saved: @MainActor () -> Void = {}
    ) async {
        await request { client in
            let identity = try activeIdentity()
            let bytes = try Messaging.buildEventEnvelope(
                fields: fields, existing: try event.existingRecord,
                deleted: false, identity: identity
            )
            try await client.updateEvent(eventIdHex: event.event_id, envelopeBytes: bytes)
            saved()
            await loadEvents()
        }
    }

    /// Deletes an event by sending its signed tombstone
    /// version (the box rejects a body-less DELETE and one
    /// whose payload is not a tombstone). RSVPs are separate
    /// records keyed by event id, so there is no RSVP cleanup
    /// here. A box refusal surfaces in plain words.
    public func deleteEvent(event: NodeEvent, deleted: @MainActor () -> Void = {}) async {
        await request { client in
            let identity = try activeIdentity()
            let bytes = try Messaging.buildEventEnvelope(
                fields: event.eventFields, existing: try event.existingRecord,
                deleted: true, identity: identity
            )
            try await client.deleteEvent(eventIdHex: event.event_id, envelopeBytes: bytes)
            deleted()
            await loadEvents()
        }
    }

    /// Posts this phone's answer for one event ("yes" or "no")
    /// as a newer type-180 RSVP, then reloads that event's RSVPs
    /// so the screen shows the box's answer, not just the tap.
    /// A failure is recorded on that event's RSVP section.
    public func postRsvp(eventIdHex: String, status: String) async {
        let key = Self.rsvpKey(forEventId: eventIdHex)
        guard status == EventRsvps.goingStatus || status == EventRsvps.notGoingStatus else {
            rsvpErrorsByEvent[key] = "That answer could not be sent. Please try again."
            return
        }
        guard !rsvpPostingEventIds.contains(key) else { return }
        // Tapping your current answer again posts nothing new.
        guard myRsvpStatus(forEventId: key) != status else { return }
        rsvpPostingEventIds.insert(key)
        defer { rsvpPostingEventIds.remove(key) }
        let saved = await request(failing: { rsvpErrorsByEvent[key] = FriendlyError.message(for: $0) }) { client in
            let identity = try activeIdentity()
            let bytes = try EventRsvps.buildEnvelope(
                eventIdHex: key, status: status, identity: identity)
            try await client.submitEventRsvp(bytes)
        }
        guard saved else { return }
        await loadRsvps(forEventId: key)
    }
}

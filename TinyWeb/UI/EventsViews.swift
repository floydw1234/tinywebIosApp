import SwiftUI

/// Calendar: the family's events and its chores.
struct CalendarView: View {
    @ObservedObject var model: AppModel
    @State private var page = Page.events

    private enum Page { case events, chores }

    private var choresTitle: String {
        let waiting = model.choreChart.chores.filter(model.choreChart.needsMyConfirming).count
        return waiting > 0 ? "Chores (\(waiting))" : "Chores"
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Show", selection: $page) {
                Text("Events").tag(Page.events)
                Text(choresTitle).tag(Page.chores)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.vertical, 8)
            switch page {
            case .events:
                EventsView(model: model, embedded: true, title: AppTab.calendar.title)
                    .marksCalendarSeen(model)
            case .chores:
                chores
            }
        }
        .background(AppBackground())
    }

    private var chores: some View {
        VStack(spacing: 0) {
            ErrorBanner(model: model)
            ScrollView { ChoreChartCard(model: model) }
                .refreshable { await model.choreChart.loadChores() }
        }
        .navigationTitle(AppTab.calendar.title)
        .task { await model.choreChart.loadChores() }
    }
}

extension View {
    /// The events in this view have been seen while it is on screen, and
    /// those that arrive meanwhile too. A tab behind another one is not
    /// on screen, though it goes on following the model.
    func marksCalendarSeen(_ model: AppModel) -> some View {
        modifier(MarksCalendarSeen(model: model))
    }
}

private struct MarksCalendarSeen: ViewModifier {
    @ObservedObject var model: AppModel
    @State private var isOnScreen = false

    func body(content: Content) -> some View {
        content
            .onAppear {
                isOnScreen = true
                model.sawCalendar()
            }
            .onDisappear { isOnScreen = false }
            .onChange(of: model.calendar.events) { if isOnScreen { model.sawCalendar() } }
    }
}

/// Events feature (id `events`): next-30-days list, times shown
/// in each event's own timezone.
struct EventsView: View {
    @ObservedObject var model: AppModel
    /// True when hosted inside another navigation stack; the list
    /// itself is unchanged.
    var embedded: Bool = false
    var title = "Events"
    @State private var showNewEvent = false

    private var sortedEvents: [NodeEvent] {
        model.calendar.events.sorted { $0.start_unix < $1.start_unix }
    }

    struct DaySection: Identifiable {
        var day: String
        var events: [NodeEvent]
        var id: String { day }
    }

    private var daySections: [DaySection] {
        var order: [String] = []
        var byDay: [String: [NodeEvent]] = [:]
        for event in sortedEvents {
            let day = Self.dayLabel(event)
            if byDay[day] == nil { order.append(day) }
            byDay[day, default: []].append(event)
        }
        return order.map { DaySection(day: $0, events: byDay[$0] ?? []) }
    }

    static func dayLabel(_ event: NodeEvent) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        formatter.timeZone = TimeZone(identifier: event.timezone) ?? .current
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(event.start_unix)))
    }

    var body: some View {
        if embedded {
            content
        } else {
            NavigationStack { content }
        }
    }

    private var content: some View {
        ZStack {
            AppBackground()
            VStack(spacing: 0) {
                ErrorBanner(model: model).padding(.top, 8)
                if sortedEvents.isEmpty {
                    ContentUnavailableView(
                        "No Events", systemImage: "calendar.badge.exclamationmark",
                        description: Text("Nothing in the next 30 days.")
                    )
                } else {
                    List {
                        ForEach(daySections) { section in
                            Section(section.day) {
                                ForEach(section.events, id: \.event_id) { event in
                                    VStack(alignment: .leading, spacing: 3) {
                                        // The header opens the detail; the
                                        // RSVP section stays outside the
                                        // link so its buttons work exactly
                                        // as before.
                                        NavigationLink {
                                            EventDetailView(model: model, event: event)
                                        } label: {
                                            VStack(alignment: .leading, spacing: 3) {
                                                HStack(spacing: 6) {
                                                    Text(event.title).font(.headline)
                                                    ActionDot(shown: model.calendar.needsMyAnswer(event))
                                                }
                                                if !event.location.isEmpty {
                                                    Label(event.location, systemImage: "mappin.and.ellipse")
                                                        .font(.subheadline).foregroundStyle(.secondary)
                                                }
                                                Text("\(AppModel.formatTime(event.start_unix, timeZoneId: event.timezone)) → \(AppModel.formatTime(event.end_unix, timeZoneId: event.timezone))")
                                                    .font(.caption).foregroundStyle(.secondary)
                                                if !event.notes.isEmpty {
                                                    Text(event.notes).font(.subheadline)
                                                }
                                            }
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .contentShape(Rectangle())
                                        }
                                        EventRsvpSection(model: model, event: event)
                                    }
                                }
                            }
                        }
                    }
                    .scrollContentBackground(.hidden)
                }
            }
        }
        .navigationTitle(title)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showNewEvent = true } label: {
                    Label("New event", systemImage: "calendar.badge.plus")
                }
            }
        }
        .sheet(isPresented: $showNewEvent) { NewEventSheet(model: model) }
        .refreshable { await model.calendar.loadEvents() }
        .task { if model.calendar.events.isEmpty { await model.calendar.loadEvents() } }
    }
}

/// One event's answers, shown in its row: your own Going /
/// Not going buttons, then the names under each answer.
/// Members with no response are not listed anywhere.
private struct EventRsvpSection: View {
    @ObservedObject var model: AppModel
    var event: NodeEvent

    private var rsvps: [NodeEventRsvp] { model.calendar.rsvps(forEventId: event.event_id) }
    private var going: [NodeEventRsvp] { EventRsvps.going(in: rsvps) }
    private var notGoing: [NodeEventRsvp] { EventRsvps.notGoing(in: rsvps) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            if let error = model.calendar.rsvpError(forEventId: event.event_id) {
                Text("Answers aren't available right now. \(error)")
                    .font(.footnote).foregroundStyle(.red)
            }
            HStack(spacing: 8) {
                answerButton(title: "Going", status: EventRsvps.goingStatus)
                answerButton(title: "Not going", status: EventRsvps.notGoingStatus)
            }
            .disabled(model.calendar.isPostingRsvp(forEventId: event.event_id))
            if rsvps.isEmpty && model.calendar.rsvpError(forEventId: event.event_id) == nil {
                Text("No answers yet.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            nameGroup(title: "Going", rsvps: going)
            nameGroup(title: "Not going", rsvps: notGoing)
        }
    }

    @ViewBuilder
    private func answerButton(title: String, status: String) -> some View {
        if model.calendar.myRsvpStatus(forEventId: event.event_id) == status {
            Button(title) {
                Task { await model.calendar.postRsvp(eventIdHex: event.event_id, status: status) }
            }
            .buttonStyle(.borderedProminent)
        } else {
            Button(title) {
                Task { await model.calendar.postRsvp(eventIdHex: event.event_id, status: status) }
            }
            .buttonStyle(.bordered)
        }
    }

    @ViewBuilder
    private func nameGroup(title: String, rsvps group: [NodeEventRsvp]) -> some View {
        if !group.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline).fontWeight(.semibold)
                ForEach(group) { rsvp in
                    Text(model.userName(forPubkeyHex: rsvp.member_pubkey))
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// One event in full: its fields plus the RSVP section.
/// Only the creator (the event's `created_by` member) also
/// gets Edit and Delete; everyone else sees detail + RSVP
/// only, with no greyed-out buttons. The box is the real
/// gate — a refusal surfaces in plain words via the banner.
struct EventDetailView: View {
    @ObservedObject var model: AppModel
    var event: NodeEvent
    @Environment(\.dismiss) private var dismiss
    @State private var showEditEvent = false
    @State private var showDeleteConfirmation = false

    /// The loaded copy, so an edit saved from here shows at
    /// once; falls back to the copy we were opened with.
    private var currentEvent: NodeEvent {
        model.calendar.events.first { $0.event_id == event.event_id } ?? event
    }

    private var isCreator: Bool {
        guard let myPubkeyHex = model.myPubkeyHex else { return false }
        return currentEvent.created_by == myPubkeyHex
    }

    var body: some View {
        ZStack {
            AppBackground()
            VStack(spacing: 0) {
                ErrorBanner(model: model).padding(.top, 8)
                List {
                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(currentEvent.title).font(.headline)
                            Text("\(AppModel.formatTime(currentEvent.start_unix, timeZoneId: currentEvent.timezone)) → \(AppModel.formatTime(currentEvent.end_unix, timeZoneId: currentEvent.timezone))")
                                .font(.subheadline).foregroundStyle(.secondary)
                            if currentEvent.all_day {
                                Text("All day").font(.subheadline).foregroundStyle(.secondary)
                            }
                            if !currentEvent.location.isEmpty {
                                Label(currentEvent.location, systemImage: "mappin.and.ellipse")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                            if !currentEvent.notes.isEmpty {
                                Text(currentEvent.notes).font(.subheadline)
                            }
                        }
                    }
                    Section {
                        EventRsvpSection(model: model, event: currentEvent)
                    }
                    if isCreator {
                        Section {
                            Button("Delete event", role: .destructive) {
                                showDeleteConfirmation = true
                            }
                        }
                    }
                }
                .scrollContentBackground(.hidden)
            }
        }
        .navigationTitle(currentEvent.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isCreator {
                ToolbarItem(placement: .primaryAction) {
                    Button { showEditEvent = true } label: {
                        Label("Edit", systemImage: "pencil")
                    }
                }
            }
        }
        .sheet(isPresented: $showEditEvent) {
            EditEventSheet(model: model, event: currentEvent)
        }
        .confirmationDialog(
            "Delete this event?", isPresented: $showDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                Task {
                    model.dismissError()
                    await model.calendar.deleteEvent(event: currentEvent, deleted: { dismiss() })
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It will be removed from the family calendar.")
        }
    }
}

/// The event fields form shared by the New Event and Edit
/// Event sheets. Recurrence (`rrule`) is not edited here; it
/// rides along unchanged in the fields the sheet builds.
private struct EventFieldsForm: View {
    @Binding var title: String
    @Binding var location: String
    @Binding var notes: String
    @Binding var start: Date
    @Binding var end: Date
    @Binding var timezoneId: String
    @Binding var allDay: Bool

    var body: some View {
        TextField("Title", text: $title)
        TextField("Location", text: $location)
        TextField("Notes", text: $notes, axis: .vertical).lineLimit(2...4)
        // The end keeps its distance from the start, and cannot be
        // before it: the box refuses such an event.
        DatePicker("Start", selection: Binding(
            get: { start },
            set: { end = EventTimes.end(end, movingStartFrom: start, to: $0); start = $0 }))
        DatePicker("End", selection: $end, in: start...)
        TextField("Timezone", text: $timezoneId)
            .autocorrectionDisabled()
        Toggle("All day", isOn: $allDay)
    }
}

/// An event's end when its start moves.
enum EventTimes {
    static func end(_ end: Date, movingStartFrom old: Date, to new: Date) -> Date {
        new.addingTimeInterval(max(0, end.timeIntervalSince(old)))
    }
}

/// Builds the fields a sheet saves from its form state; the
/// `rrule` is carried through untouched (no recurrence editor).
private func eventFields(
    title: String, notes: String, location: String,
    start: Date, end: Date, timezoneId: String,
    allDay: Bool, rrule: String
) -> Messaging.EventFields {
    Messaging.EventFields(
        title: title.trimmingCharacters(in: .whitespaces),
        notes: notes, location: location,
        startUnix: Int64(start.timeIntervalSince1970),
        endUnix: Int64(end.timeIntervalSince1970),
        timezone: timezoneId.isEmpty ? "America/Denver" : timezoneId,
        allDay: allDay, rrule: rrule
    )
}

struct NewEventSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var location = ""
    @State private var notes = ""
    @State private var start = Date().addingTimeInterval(3600)
    @State private var end = Date().addingTimeInterval(7200)
    @State private var timezoneId = "America/Denver"
    @State private var allDay = false
    @State private var isSaving = false

    var body: some View {
        NavigationStack {
            Form {
                EventFieldsForm(
                    title: $title, location: $location, notes: $notes,
                    start: $start, end: $end, timezoneId: $timezoneId,
                    allDay: $allDay
                )
                if let error = model.errorMessage {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
            }
            .navigationTitle("New Event")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        let fields = eventFields(
                            title: title, notes: notes, location: location,
                            start: start, end: end, timezoneId: timezoneId,
                            allDay: allDay, rrule: ""
                        )
                        isSaving = true
                        Task {
                            model.dismissError()
                            await model.calendar.createEvent(fields: fields, saved: { dismiss() })
                            isSaving = false
                        }
                    }
                    .disabled(isSaving || title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}

/// The same form as New Event, prefilled with the event's
/// current fields; saving sends a new version of the event.
struct EditEventSheet: View {
    @ObservedObject var model: AppModel
    var event: NodeEvent
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var location: String
    @State private var notes: String
    @State private var start: Date
    @State private var end: Date
    @State private var timezoneId: String
    @State private var allDay: Bool
    @State private var isSaving = false

    init(model: AppModel, event: NodeEvent) {
        _model = ObservedObject(wrappedValue: model)
        self.event = event
        _title = State(initialValue: event.title)
        _location = State(initialValue: event.location)
        _notes = State(initialValue: event.notes)
        _start = State(initialValue: Date(timeIntervalSince1970: TimeInterval(event.start_unix)))
        _end = State(initialValue: Date(timeIntervalSince1970: TimeInterval(event.end_unix)))
        _timezoneId = State(initialValue: event.timezone)
        _allDay = State(initialValue: event.all_day)
    }

    var body: some View {
        NavigationStack {
            Form {
                EventFieldsForm(
                    title: $title, location: $location, notes: $notes,
                    start: $start, end: $end, timezoneId: $timezoneId,
                    allDay: $allDay
                )
                if let error = model.errorMessage {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
            }
            .navigationTitle("Edit Event")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let fields = eventFields(
                            title: title, notes: notes, location: location,
                            start: start, end: end, timezoneId: timezoneId,
                            allDay: allDay, rrule: event.rrule
                        )
                        isSaving = true
                        Task {
                            model.dismissError()
                            await model.calendar.updateEvent(event: event, fields: fields, saved: { dismiss() })
                            isSaving = false
                        }
                    }
                    .disabled(isSaving || title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}

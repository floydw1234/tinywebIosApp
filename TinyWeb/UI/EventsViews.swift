import SwiftUI

/// Events feature (id `events`): next-30-days list, times shown
/// in each event's own timezone.
struct EventsView: View {
    @ObservedObject var model: AppModel
    /// True when hosted inside another navigation stack (the
    /// Kitchen); the list itself is unchanged.
    var embedded: Bool = false
    @State private var showNewEvent = false

    private var sortedEvents: [NodeEvent] {
        model.events.sorted { $0.start_unix < $1.start_unix }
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
                                        Text(event.title).font(.headline)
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
                                }
                            }
                        }
                    }
                    .scrollContentBackground(.hidden)
                }
            }
        }
        .navigationTitle("Events")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showNewEvent = true } label: {
                    Label("New event", systemImage: "calendar.badge.plus")
                }
            }
        }
        .sheet(isPresented: $showNewEvent) { NewEventSheet(model: model) }
        .refreshable { await model.loadEvents() }
        .task { if model.events.isEmpty { await model.loadEvents() } }
    }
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

    var body: some View {
        NavigationStack {
            Form {
                TextField("Title", text: $title)
                TextField("Location", text: $location)
                TextField("Notes", text: $notes, axis: .vertical).lineLimit(2...4)
                DatePicker("Start", selection: $start)
                DatePicker("End", selection: $end)
                TextField("Timezone", text: $timezoneId)
                    .autocorrectionDisabled()
                Toggle("All day", isOn: $allDay)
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
                        let fields = Messaging.EventFields(
                            title: title.trimmingCharacters(in: .whitespaces),
                            notes: notes, location: location,
                            startUnix: Int64(start.timeIntervalSince1970),
                            endUnix: Int64(end.timeIntervalSince1970),
                            timezone: timezoneId.isEmpty ? "America/Denver" : timezoneId,
                            allDay: allDay
                        )
                        Task {
                            await model.createEvent(fields: fields)
                            if model.errorMessage == nil { dismiss() }
                        }
                    }
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}

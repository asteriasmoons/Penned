import SwiftUI

struct ExistingEventPickerRequest: Identifiable {
    let id = UUID()
}

struct ExistingEventPickerSheet: View {
    let session: TipTapEditorSession
    var canInsertEvent: () -> Bool = { true }
    @Environment(\.dismiss) private var dismiss
    @State private var events: [CalendarEvent] = []
    @State private var isLoading = true
    @State private var status: String?
    @State private var pageIndex = 0
    @State private var pageAnchor = Calendar.current.startOfDay(for: Date())
    @State private var didSelectEvent = false
    private let calendarService = AppleCalendarService()

    private var pageRange: DateInterval {
        let calendar = Calendar.current
        let start = calendar.dateInterval(of: .weekOfYear, for: pageAnchor)?.start
            ?? calendar.startOfDay(for: pageAnchor)
        let first = calendar.date(byAdding: .weekOfYear, value: pageIndex, to: start) ?? start
        let last = calendar.date(byAdding: .weekOfYear, value: 1, to: first)
            ?? first.addingTimeInterval(7 * 86_400)
        return DateInterval(start: first, end: last)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Button { pageIndex -= 1 } label: { Image(systemName: "chevron.left") }
                        .accessibilityLabel("Previous week")
                    Spacer(minLength: 0)
                    Text("\(pageRange.start.formatted(date: .abbreviated, time: .omitted)) – \(pageRange.end.addingTimeInterval(-1).formatted(date: .abbreviated, time: .omitted))")
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 0)
                    Button { pageIndex += 1 } label: { Image(systemName: "chevron.right") }
                        .accessibilityLabel("Next week")
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                Group {
                    if isLoading { Spacer(); ProgressView("Loading events…"); Spacer() }
                    else if let status {
                        Spacer()
                        ContentUnavailableView(status, systemImage: "calendar")
                        Spacer()
                    } else {
                        List(events) { event in
                            Button {
                                guard canInsertEvent() else { return }
                                didSelectEvent = true
                                session.insertLinkedCalendarEvent(event)
                                dismiss()
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(event.title)
                                    Text(event.start.formatted(date: .abbreviated, time: .omitted))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Existing Event")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .task(id: pageIndex) { await loadPage() }
            .onDisappear { if !didSelectEvent { session.cancelExistingEventPicker() } }
        }
    }

    private func loadPage() async {
        isLoading = true
        status = nil
        events = []
        do {
            let currentAccess = await calendarService.access()
            let access = currentAccess == .notRequested
                ? try await calendarService.requestAccess() : currentAccess
            guard !Task.isCancelled else { return }
            guard access == .allowed else {
                status = "Calendar access is required to select an event."
                isLoading = false
                return
            }
            let range = pageRange
            let pageEvents = await calendarService.events(in: range)
                .filter { range.contains($0.start) }
                .sorted {
                    if $0.start != $1.start { return $0.start < $1.start }
                    if $0.title != $1.title { return $0.title < $1.title }
                    return $0.id < $1.id
                }
            guard !Task.isCancelled else { return }
            events = pageEvents
            if pageEvents.isEmpty { status = "No events this week." }
        } catch {
            guard !Task.isCancelled else { return }
            status = "Unable to load calendar events."
        }
        isLoading = false
    }
}

struct LinkedCalendarEventRequest: Identifiable {
    let id = UUID()
    let eventID: String
    let identity: CalendarEventIdentity
    let start: Date
}

struct LinkedCalendarEventDetailPresentation: View {
    let request: LinkedCalendarEventRequest
    @EnvironmentObject private var environment: AppEnvironment
    @State private var event: CalendarEvent?
    @State private var unavailable = false

    var body: some View {
        Group {
            if let event {
                CalendarEventDetailSheet(event: event, model: environment.calendar)
            } else if unavailable {
                ContentUnavailableView("Event unavailable", systemImage: "calendar")
            } else {
                ProgressView("Opening event…")
            }
        }
        .task(id: request.id) {
            let service = AppleCalendarService()
            let calendar = Calendar.current
            let start = calendar.date(byAdding: .day, value: -7, to: request.start) ?? request.start
            let end = calendar.date(byAdding: .day, value: 8, to: request.start) ?? request.start.addingTimeInterval(8 * 86_400)
            let matches = await service.events(in: DateInterval(start: start, end: end))
            guard !Task.isCancelled else { return }
            guard let found = matches.first(where: { $0.identity.key == request.eventID })
                ?? matches.first(where: {
                    $0.identity.calendarID == request.identity.calendarID &&
                    $0.identity.localID == request.identity.localID &&
                    $0.identity.occurrenceKey == request.identity.occurrenceKey
                }) else {
                unavailable = true
                return
            }
            environment.calendar.select(found.start)
            environment.calendar.activate()
            await environment.calendar.refreshAndWait()
            guard !Task.isCancelled else { return }
            environment.calendar.selectedEvent = found
            event = found
        }
    }
}

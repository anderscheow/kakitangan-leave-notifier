import AppKit
import SwiftUI


/// Google Calendar–style event editor: time, repeat, guests with free/busy, Meet, and invites.
struct NewMeetingSheet: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var suggestions: MeetingSuggestionStore
    let event: GoogleCalendarEvent?
    @Environment(\.dismiss) private var dismiss

    @State private var draft: MeetingDraft

    init(suggestions: MeetingSuggestionStore, event: GoogleCalendarEvent? = nil) {
        self.suggestions = suggestions
        self.event = event
        _draft = State(initialValue: event.map { MeetingDraft(event: $0) } ?? MeetingDraft())
    }
    @State private var guestQuery = ""
    @State private var guestInputError: String?
    @State private var availability: [String: GuestAvailability] = [:]
    @State private var availabilityCheckedFor: AvailabilityRequest?
    @State private var isCheckingAvailability = false
    @State private var availabilityError: String?
    @State private var createError: String?
    /// Parent event of the repeating series being edited; edits target it so they cover every
    /// occurrence. Nil for new or single meetings.
    @State private var seriesEvent: GoogleCalendarEvent?
    @State private var isLoadingSeries = false
    @State private var seriesLoadError: String?
    @State private var isEditingCustomRepeat = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    TextField("Title", text: $draft.title, prompt: .leavePrompt("Add title"))
                        .leaveInputField()
                        .font(.title3)

                    MeetingFormSection(title: "When", icon: "clock") {
                        scheduleFields
                    }
                    MeetingFormSection(title: "Guests", icon: "person.2") {
                        guestFields
                    }
                    MeetingFormSection(title: "Details", icon: "text.alignleft") {
                        detailFields
                    }
                }
                .padding(24)
                // Guests, rooms, repeat options, and availability results ease in as the draft changes.
                .leaveAnimation(value: formAnimationKey)
            }

            Divider()

            footer
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
        }
        .frame(width: 540, height: 660)
        .background(LeaveBackdrop())
        .task {
            await model.loadManagedEmployeesIfNeeded()
        }
        .task {
            await suggestions.prepare(upcomingEvents: model.calendarEvents)
        }
        .task {
            await loadSeriesIfNeeded()
        }
        .sheet(isPresented: $isEditingCustomRepeat) {
            CustomRepeatSheet(recurrence: draft.recurrence, startDate: draft.startDate) { recurrence in
                draft.setRecurrence(recurrence)
            }
        }
    }

    /// The event saves are sent to: the series parent when editing a repeating meeting.
    private var targetEvent: GoogleCalendarEvent? {
        seriesEvent ?? event
    }

    /// Opening one occurrence of a repeating meeting edits the whole series, so load the parent
    /// event and show its dates and rule instead of the clicked occurrence.
    private func loadSeriesIfNeeded() async {
        guard let event, event.recurringEventID != nil, seriesEvent == nil else {
            return
        }
        isLoadingSeries = true
        defer { isLoadingSeries = false }
        do {
            let series = try await model.meetingSeries(for: event)
            seriesEvent = series
            draft = MeetingDraft(event: series)
        } catch {
            seriesLoadError = "The meeting series could not be loaded: \(error.localizedDescription)"
        }
    }

    // MARK: - When

    @ViewBuilder
    private var scheduleFields: some View {
        Toggle("All day", isOn: $draft.isAllDay)

        MeetingDateRow(title: "Starts", selection: startBinding, elements: dateElements)
        MeetingDateRow(title: "Ends", selection: $draft.endDate, elements: dateElements)

        repeatControls
    }

    /// Google Calendar–style Repeat menu: start-date presets plus a Custom dialog.
    @ViewBuilder
    private var repeatControls: some View {
        HStack(spacing: 12) {
            Text("Repeat")
            Menu {
                Button("Does not repeat") {
                    draft.setRecurrence(MeetingRecurrence(endDate: draft.recurrence.endDate))
                }
                ForEach(Array(draft.recurrencePresets().enumerated()), id: \.offset) { _, preset in
                    Button(preset.summary(startDate: draft.startDate)) {
                        draft.setRecurrence(preset)
                    }
                }
                Divider()
                Button("Custom…") {
                    isEditingCustomRepeat = true
                }
            } label: {
                Text(draft.recurrenceSummary)
            }
            .fixedSize()
            .disabled(isLoadingSeries)
            .accessibilityLabel("Repeat")
        }

        seriesStatus
    }

    @ViewBuilder
    private var seriesStatus: some View {
        if isLoadingSeries {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Loading the meeting series…")
                    .font(.caption)
                    .foregroundStyle(Color.leaveMuted)
            }
        } else if let seriesLoadError {
            Text(seriesLoadError)
                .font(.caption)
                .foregroundStyle(Color.leaveOrange)
                .fixedSize(horizontal: false, vertical: true)
        } else if seriesEvent != nil {
            Text(draft.keepsOriginalRecurrence
                ? "Editing all events in this series. Dates show the first meeting. Its repeat rule was set in Google Calendar and is kept unless you choose a new one."
                : "Editing all events in this series. Dates show the first meeting.")
                .font(.caption)
                .foregroundStyle(Color.leaveMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var dateElements: NSDatePicker.ElementFlags {
        draft.isAllDay ? .yearMonthDay : [.yearMonthDay, .hourMinute]
    }

    /// Moving the start drags the end along so the meeting keeps its length.
    private var startBinding: Binding<Date> {
        Binding(
            get: { draft.startDate },
            set: { draft.moveStart(to: $0) },
        )
    }

    // MARK: - Guests

    @ViewBuilder
    private var guestFields: some View {
        GuestAutocompleteField(
            draft: $draft,
            query: $guestQuery,
            inputError: $guestInputError,
            suggestions: suggestions,
            employees: model.allManagedEmployees,
        )

        moreSuggestionsControls

        if let ownerAvailability {
            HStack(spacing: 8) {
                Text("Your calendar")
                    .font(.caption)
                    .foregroundStyle(Color.leaveMuted)
                GuestAvailabilityBadge(availability: ownerAvailability)
            }
        }

        ForEach(draft.guestEmails, id: \.self) { email in
            guestRow(email)
                .leaveTransition()
        }

        availabilityControls

        Toggle("Send invitations to guests", isOn: $draft.sendsInvitations)
            .disabled(!draft.canSendInvitations)
    }

    private func guestRow(_ email: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "person.crop.circle")
                .foregroundStyle(Color.leaveAccent)
            VStack(alignment: .leading, spacing: 1) {
                Text(guestName(for: email) ?? email)
                    .font(.subheadline)
                    .foregroundStyle(Color.leaveInk)
                    .lineLimit(1)
                if guestName(for: email) != nil {
                    Text(email)
                        .font(.caption)
                        .foregroundStyle(Color.leaveMuted)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if let status = currentAvailability(for: email) {
                GuestAvailabilityBadge(availability: status)
                    .transition(.opacity)
            }
            Button {
                draft.removeGuest(email)
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.liquidGlass)
            .controlSize(.small)
            .accessibilityLabel("Remove \(email)")
        }
    }

    @ViewBuilder
    private var availabilityControls: some View {
        if !draft.availabilityEmails.isEmpty {
            HStack(spacing: 10) {
                Button {
                    checkAvailability()
                } label: {
                    Label(isAvailabilityCurrent ? "Recheck availability" : "Check availability", systemImage: "calendar.badge.clock")
                }
                .buttonStyle(.liquidGlass)
                .controlSize(.small)
                .disabled(isCheckingAvailability || draft.validationMessage() != nil)

                if isCheckingAvailability {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            if let availabilityError {
                Text(availabilityError)
                    .font(.caption)
                    .foregroundStyle(Color.leaveOrange)
                    .fixedSize(horizontal: false, vertical: true)
            } else if draft.recurrence.repeats {
                Text("Availability covers the first meeting in the series.")
                    .font(.caption)
                    .foregroundStyle(Color.leaveMuted)
            }
        }
    }

    private func guestName(for email: String) -> String? {
        suggestions.displayName(for: email, employees: model.allManagedEmployees)
    }

    /// Offers the optional sources that need consent. Hidden once each is granted or declined.
    @ViewBuilder
    private var moreSuggestionsControls: some View {
        let needsGoogle = model.isGoogleCalendarConnected && !suggestions.hasAllGoogleSuggestionScopes
        let needsContacts = suggestions.macContactsAccess == .notDetermined
        if needsGoogle || needsContacts {
            HStack(spacing: 8) {
                Text("More suggestions:")
                    .font(.caption)
                    .foregroundStyle(Color.leaveMuted)
                if needsGoogle {
                    Button {
                        Task { await suggestions.connectGoogleSuggestions(upcomingEvents: model.calendarEvents) }
                    } label: {
                        Label("Google directory & rooms", systemImage: "building.2")
                    }
                    .buttonStyle(.liquidGlass)
                    .controlSize(.small)
                    .disabled(suggestions.isConnectingGoogle)
                    .help("Search your Workspace directory and Google contacts, and list room calendars you've added.")
                }
                if needsContacts {
                    Button {
                        Task { await suggestions.connectMacContacts() }
                    } label: {
                        Label("Mac Contacts", systemImage: "book.closed")
                    }
                    .buttonStyle(.liquidGlass)
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: - Availability

    private var currentRequest: AvailabilityRequest {
        AvailabilityRequest(interval: draft.occupiedInterval(), guests: draft.availabilityEmails.map { $0.lowercased() })
    }

    /// Results are only shown while the time and guest list still match what was checked.
    private var isAvailabilityCurrent: Bool {
        availabilityCheckedFor == currentRequest
    }

    private func currentAvailability(for email: String) -> GuestAvailability? {
        guard isAvailabilityCurrent else {
            return nil
        }
        return availability[email.lowercased()]
    }

    private var ownerAvailability: GuestAvailability? {
        let ownerEmail = model.googleCalendar.ownerEmail
        guard !ownerEmail.isEmpty, !draft.hasGuest(ownerEmail) else {
            return nil
        }
        return currentAvailability(for: ownerEmail)
    }

    private func checkAvailability() {
        let request = currentRequest
        isCheckingAvailability = true
        availabilityError = nil
        Task {
            defer { isCheckingAvailability = false }
            do {
                availability = try await model.guestAvailability(for: draft)
                availabilityCheckedFor = request
            } catch {
                availabilityError = error.localizedDescription
            }
        }
    }

    // MARK: - Details

    @ViewBuilder
    private var detailFields: some View {
        Toggle("Add Google Meet video conferencing", isOn: $draft.addsGoogleMeet)

        LocationAutocompleteField(draft: $draft, suggestions: suggestions)

        ForEach(draft.rooms) { room in
            roomRow(room)
                .leaveTransition()
        }

        TextEditor(text: $draft.notes)
            .font(.body)
            .hidingScrollContentBackground()
            .frame(minHeight: 80)
            .overlay(alignment: .topLeading) {
                if draft.notes.isEmpty {
                    // Leading 5 matches NSTextView's line fragment padding.
                    Text("Add description")
                        .foregroundStyle(Color.leaveMuted)
                        .padding(.leading, 5)
                        .allowsHitTesting(false)
                }
            }
            .leaveInputField()
    }

    private func roomRow(_ room: MeetingRoom) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "building.2")
                .foregroundStyle(Color.leaveAccent)
            Text(room.name)
                .font(.subheadline)
                .foregroundStyle(Color.leaveInk)
                .lineLimit(1)
            Spacer(minLength: 8)
            if let status = currentAvailability(for: room.email) {
                GuestAvailabilityBadge(availability: status)
                    .transition(.opacity)
            }
            Button {
                draft.removeRoom(room)
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.liquidGlass)
            .controlSize(.small)
            .accessibilityLabel("Remove room \(room.name)")
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 12) {
            if let message = createError ?? draft.validationMessage() {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(Color.leaveOrange)
                    .fixedSize(horizontal: false, vertical: true)
                    .leaveTransition(edge: .bottom)
            }

            Spacer(minLength: 8)

            Button("Cancel") {
                dismiss()
            }
            .buttonStyle(.liquidGlass)
            .keyboardShortcut(.cancelAction)

            // ⌘↩ rather than ↩, because Return in the guest field adds a guest.
            Button {
                save()
            } label: {
                if isSaving {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Text(event == nil ? "Create" : "Save changes")
                }
            }
            .buttonStyle(.liquidGlassProminent)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(isSaving || isLoadingSeries || seriesLoadError != nil || draft.validationMessage() != nil)
            .help(event == nil ? "Create meeting (⌘↩)" : "Save meeting changes (⌘↩)")
        }
        .leaveAnimation(value: createError ?? draft.validationMessage())
    }

    private var isSaving: Bool {
        if let targetEvent {
            return model.updatingEventIDs.contains(targetEvent.id)
        }
        return model.isCreatingMeeting
    }

    /// Everything whose change should animate the form, combined so one animation drives it.
    private var formAnimationKey: [String] {
        draft.guestEmails
            + draft.rooms.map(\.email)
            + ["repeats:\(draft.recurrence.repeats)", "available:\(isAvailabilityCurrent)"]
    }

    private func save() {
        // Don't silently drop an address that was typed but not yet committed.
        guestInputError = GuestAutocompleteField.commit(query: &guestQuery, into: &draft)
        guard guestInputError == nil else {
            return
        }
        createError = nil
        Task {
            let didSave: Bool
            if let targetEvent {
                didSave = await model.updateMeeting(targetEvent, with: draft)
            } else {
                didSave = await model.createMeeting(draft)
            }
            if didSave {
                dismiss()
            } else {
                createError = model.statusMessage
            }
        }
    }
}


/// Labelled date row matching the layout of a native `DatePicker` with a leading title.
private struct MeetingDateRow: View {
    let title: String
    @Binding var selection: Date
    let elements: NSDatePicker.ElementFlags

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .foregroundStyle(Color.leaveInk)
            Spacer(minLength: 8)
            LeaveDateField(selection: $selection, elements: elements, accessibilityLabel: title)
                .fixedSize()
                .leaveInputField()
        }
    }
}


private struct AvailabilityRequest: Equatable {
    let interval: DateInterval
    let guests: [String]
}


private struct MeetingFormSection<Content: View>: View {
    let title: String
    let icon: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: icon)
                .font(.headline)
                .foregroundStyle(Color.leaveInk)
            SurfaceCard {
                VStack(alignment: .leading, spacing: 10) {
                    content
                }
            }
        }
    }
}


private struct GuestAvailabilityBadge: View {
    let availability: GuestAvailability

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .statusChip(color)
            .help(helpText)
    }

    private var text: String {
        switch availability {
        case .free:
            return "Free"
        case let .busy(periods):
            guard let first = periods.first else {
                return "Busy"
            }
            let range = "\(first.start.formatted(date: .omitted, time: .shortened))–\(first.end.formatted(date: .omitted, time: .shortened))"
            return periods.count > 1 ? "Busy \(range) +\(periods.count - 1)" : "Busy \(range)"
        case .unknown:
            return "Unknown"
        }
    }

    private var helpText: String {
        switch availability {
        case .free:
            return "No conflicts during this meeting."
        case let .busy(periods):
            return periods
                .map { "\($0.start.formatted(date: .abbreviated, time: .shortened)) – \($0.end.formatted(date: .omitted, time: .shortened))" }
                .joined(separator: "\n")
        case let .unknown(reason):
            return "Availability unavailable: \(reason)"
        }
    }

    private var color: Color {
        switch availability {
        case .free:
            return .leaveSuccess
        case .busy:
            return .leaveOrange
        case .unknown:
            return .leaveMuted
        }
    }
}


/// Google Calendar's "Custom recurrence" dialog: interval and unit, weekly days, monthly pattern,
/// and how the series ends. Changes apply only when Done is pressed.
private struct CustomRepeatSheet: View {
    let startDate: Date
    let onDone: (MeetingRecurrence) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var recurrence: MeetingRecurrence
    private let calendar = Calendar.current

    init(recurrence: MeetingRecurrence, startDate: Date, onDone: @escaping (MeetingRecurrence) -> Void) {
        self.startDate = startDate
        self.onDone = onDone
        _recurrence = State(initialValue: recurrence.customSeed(startDate: startDate))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Custom recurrence")
                .font(.headline)
                .foregroundStyle(Color.leaveInk)

            intervalRow

            switch recurrence.frequency {
            case .weekly:
                weekdayRow
            case .monthly:
                monthlyRow
            case .none, .daily, .yearly:
                EmptyView()
            }

            endRows

            if let validationMessage {
                Label(validationMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(Color.leaveOrange)
            }

            HStack(spacing: 10) {
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                .buttonStyle(.liquidGlass)
                .keyboardShortcut(.cancelAction)

                Button("Done") {
                    onDone(recurrence)
                    dismiss()
                }
                .buttonStyle(.liquidGlassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(validationMessage != nil)
            }
        }
        .padding(24)
        .frame(width: 400)
        .background(LeaveBackdrop())
    }

    private var intervalRow: some View {
        HStack(spacing: 10) {
            Text("Repeat every")
            Stepper(value: $recurrence.interval, in: MeetingRecurrence.intervalRange) {
                Text("\(recurrence.interval)")
                    .monospacedDigit()
                    .frame(minWidth: 20)
            }
            .fixedSize()
            Picker("Unit", selection: frequencyBinding) {
                ForEach(MeetingRecurrenceFrequency.repeating) { frequency in
                    Text(frequency.unitTitle(count: recurrence.interval)).tag(frequency)
                }
            }
            .labelsHidden()
            .fixedSize()
        }
    }

    /// Switching unit seeds the options Google would preselect for the new unit.
    private var frequencyBinding: Binding<MeetingRecurrenceFrequency> {
        Binding(
            get: { recurrence.frequency },
            set: { frequency in
                recurrence.frequency = frequency
                if frequency == .weekly, recurrence.weekdays.isEmpty {
                    recurrence.weekdays = [MeetingWeekday(of: startDate, calendar: calendar)]
                }
                if frequency == .monthly, !monthlyPatterns.contains(recurrence.monthlyPattern) {
                    recurrence.monthlyPattern = .dayOfMonth
                }
            },
        )
    }

    private var weekdayRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Repeat on")
                .font(.subheadline)
                .foregroundStyle(Color.leaveMuted)
            HStack(spacing: 6) {
                ForEach(orderedWeekdays) { weekday in
                    weekdayToggle(weekday)
                }
            }
        }
    }

    private func weekdayToggle(_ weekday: MeetingWeekday) -> some View {
        let isSelected = recurrence.weekdays.contains(weekday)
        return Button {
            // Like Google, at least one day must stay selected.
            if isSelected, recurrence.weekdays.count > 1 {
                recurrence.weekdays.remove(weekday)
            } else {
                recurrence.weekdays.insert(weekday)
            }
        } label: {
            Text(weekday.initial(calendar: calendar))
                .font(.caption.weight(.semibold))
                .frame(width: 28, height: 28)
                .foregroundStyle(isSelected ? Color.white : Color.leaveInk)
                .background(Circle().fill(isSelected ? Color.leaveAccent : Color.leaveInputFill))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(weekday.name(calendar: calendar))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// Week starts on the user's first weekday, as in Google Calendar.
    private var orderedWeekdays: [MeetingWeekday] {
        (0..<7).compactMap { offset in
            MeetingWeekday(rawValue: (calendar.firstWeekday - 1 + offset) % 7 + 1)
        }
    }

    private var monthlyPatterns: [MeetingMonthlyPattern] {
        MeetingRecurrence.monthlyPatterns(startDate: startDate, calendar: calendar)
    }

    private var monthlyRow: some View {
        Picker("Monthly", selection: $recurrence.monthlyPattern) {
            ForEach(monthlyPatterns, id: \.self) { pattern in
                Text("Monthly " + recurrence.monthlyPatternTitle(pattern, startDate: startDate, calendar: calendar))
                    .tag(pattern)
            }
        }
        .labelsHidden()
        .fixedSize()
    }

    private var endRows: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Ends")
                .font(.subheadline)
                .foregroundStyle(Color.leaveMuted)

            endRow(.never) {
                Text("Never")
            }
            endRow(.onDate) {
                Text("On")
                LeaveDateField(
                    selection: $recurrence.endDate,
                    elements: .yearMonthDay,
                    accessibilityLabel: "Repeat end date",
                )
                .fixedSize()
                .leaveInputField()
                .disabled(recurrence.end != .onDate)
            }
            endRow(.afterOccurrences) {
                Text("After")
                Stepper(
                    "\(recurrence.occurrenceCount) occurrence\(recurrence.occurrenceCount == 1 ? "" : "s")",
                    value: $recurrence.occurrenceCount,
                    in: MeetingRecurrence.occurrenceRange,
                )
                .disabled(recurrence.end != .afterOccurrences)
            }
        }
    }

    /// One radio option with its inline input, like Google's Ends group.
    private func endRow<Content: View>(_ end: MeetingRecurrenceEnd, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 10) {
            Button {
                recurrence.end = end
            } label: {
                Image(systemName: recurrence.end == end ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(Color.leaveAccent)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(recurrence.end == end ? .isSelected : [])
            content()
        }
    }

    private var validationMessage: String? {
        if recurrence.end == .onDate,
           calendar.startOfDay(for: recurrence.endDate) < calendar.startOfDay(for: startDate) {
            return "The end date must be on or after the first meeting."
        }
        return nil
    }
}

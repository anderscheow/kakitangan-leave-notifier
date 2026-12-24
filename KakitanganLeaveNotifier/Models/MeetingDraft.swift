import Foundation


/// RFC 5545 `FREQ` values the editor supports, matching Google Calendar's custom-repeat units.
enum MeetingRecurrenceFrequency: String, CaseIterable, Identifiable {
    case none
    case daily = "DAILY"
    case weekly = "WEEKLY"
    case monthly = "MONTHLY"
    case yearly = "YEARLY"

    var id: String { rawValue }

    static let repeating: [MeetingRecurrenceFrequency] = [.daily, .weekly, .monthly, .yearly]

    func unitTitle(count: Int) -> String {
        let singular: String
        switch self {
        case .none:
            return ""
        case .daily:
            singular = "day"
        case .weekly:
            singular = "week"
        case .monthly:
            singular = "month"
        case .yearly:
            singular = "year"
        }
        return count == 1 ? singular : singular + "s"
    }
}


/// Day of the week, keyed by `Calendar` weekday numbers (1 = Sunday) with its RFC 5545 code.
enum MeetingWeekday: Int, CaseIterable, Identifiable, Comparable {
    case sunday = 1, monday, tuesday, wednesday, thursday, friday, saturday

    var id: Int { rawValue }

    var code: String {
        ["SU", "MO", "TU", "WE", "TH", "FR", "SA"][rawValue - 1]
    }

    init?(code: String) {
        guard let weekday = Self.allCases.first(where: { $0.code == code }) else {
            return nil
        }
        self = weekday
    }

    init(of date: Date, calendar: Calendar) {
        self = MeetingWeekday(rawValue: calendar.component(.weekday, from: date)) ?? .monday
    }

    static let workweek: Set<MeetingWeekday> = [.monday, .tuesday, .wednesday, .thursday, .friday]

    /// Monday-first, the order Google Calendar writes `BYDAY` in.
    private var mondayFirstIndex: Int {
        (rawValue + 5) % 7
    }

    static func < (lhs: MeetingWeekday, rhs: MeetingWeekday) -> Bool {
        lhs.mondayFirstIndex < rhs.mondayFirstIndex
    }

    func name(calendar: Calendar) -> String {
        calendar.weekdaySymbols[rawValue - 1]
    }

    func shortName(calendar: Calendar) -> String {
        calendar.shortWeekdaySymbols[rawValue - 1]
    }

    func initial(calendar: Calendar) -> String {
        calendar.veryShortWeekdaySymbols[rawValue - 1]
    }
}


/// Which day a monthly series lands on. The actual day comes from the series start, so moving
/// the start keeps the rule consistent instead of leaving it pinned to the old date.
enum MeetingMonthlyPattern: Hashable {
    /// Same day number each month, e.g. "on day 24".
    case dayOfMonth
    /// Same weekday and week, e.g. "on the fourth Thursday".
    case weekdayOfMonth
    /// Last occurrence of the weekday, e.g. "on the last Thursday".
    case lastWeekdayOfMonth
}


enum MeetingRecurrenceEnd: String, CaseIterable, Identifiable {
    case never
    case onDate
    case afterOccurrences

    var id: String { rawValue }
}


/// Week-of-month position of a date, used for "the fourth Thursday" style monthly rules.
struct MonthlyWeekdayPosition {
    let weekday: MeetingWeekday
    /// 1...5, counted from the start of the month.
    let ordinal: Int
    /// Whether no later occurrence of this weekday exists in the month.
    let isLast: Bool

    init(of date: Date, calendar: Calendar) {
        let day = calendar.component(.day, from: date)
        let daysInMonth = calendar.range(of: .day, in: .month, for: date)?.count ?? 31
        weekday = MeetingWeekday(of: date, calendar: calendar)
        ordinal = (day - 1) / 7 + 1
        isLast = day + 7 > daysInMonth
    }

    /// Fifth occurrences only exist in some months, so they repeat as "last" like Google does.
    var supportsOrdinal: Bool {
        ordinal <= 4
    }

    var ordinalName: String {
        ["first", "second", "third", "fourth", "fifth"][min(ordinal, 5) - 1]
    }
}


/// A Google Calendar–style repeat rule. Presets and the Custom dialog both produce this value, and
/// it converts to and from the RRULE line Google stores on the series.
struct MeetingRecurrence: Equatable {
    static let occurrenceRange = 1...730
    static let intervalRange = 1...99

    var frequency: MeetingRecurrenceFrequency = .none
    var interval: Int = 1
    /// Weekly days. Empty means "the start date's weekday", which Google infers from the start.
    var weekdays: Set<MeetingWeekday> = []
    var monthlyPattern: MeetingMonthlyPattern = .dayOfMonth
    var end: MeetingRecurrenceEnd = .never
    var endDate: Date
    var occurrenceCount: Int = 10

    var repeats: Bool {
        frequency != .none
    }

    // MARK: Presets

    /// The quick choices in Google Calendar's Repeat menu for a series starting on `startDate`.
    static func presets(startDate: Date, endDate: Date, calendar: Calendar = .current) -> [MeetingRecurrence] {
        let position = MonthlyWeekdayPosition(of: startDate, calendar: calendar)
        let base = MeetingRecurrence(endDate: endDate)
        var daily = base
        daily.frequency = .daily
        var weekly = base
        weekly.frequency = .weekly
        var monthly = base
        monthly.frequency = .monthly
        monthly.monthlyPattern = position.supportsOrdinal ? .weekdayOfMonth : .lastWeekdayOfMonth
        var yearly = base
        yearly.frequency = .yearly
        var weekdays = base
        weekdays.frequency = .weekly
        weekdays.weekdays = MeetingWeekday.workweek
        return [daily, weekly, monthly, yearly, weekdays]
    }

    /// Starting point for the Custom dialog: the current rule, or weekly on the start's weekday.
    func customSeed(startDate: Date, calendar: Calendar = .current) -> MeetingRecurrence {
        var seed = self
        if !seed.repeats {
            seed.frequency = .weekly
        }
        if seed.frequency == .weekly, seed.weekdays.isEmpty {
            seed.weekdays = [MeetingWeekday(of: startDate, calendar: calendar)]
        }
        // Show the pattern the start can satisfy, so the monthly picker always has a selection.
        seed.monthlyPattern = Self.resolved(seed.monthlyPattern, for: MonthlyWeekdayPosition(of: startDate, calendar: calendar))
        return seed
    }

    // MARK: RRULE

    /// RFC 5545 rule for Google's `recurrence` field, or nil when the meeting doesn't repeat.
    func rule(startDate: Date, isAllDay: Bool, calendar: Calendar = .current) -> String? {
        guard repeats else {
            return nil
        }
        var parts = ["FREQ=\(frequency.rawValue)"]
        let clampedInterval = min(max(interval, Self.intervalRange.lowerBound), Self.intervalRange.upperBound)
        if clampedInterval > 1 {
            parts.append("INTERVAL=\(clampedInterval)")
        }
        switch frequency {
        case .weekly:
            let startWeekday = MeetingWeekday(of: startDate, calendar: calendar)
            // A lone start weekday is what Google infers anyway, so omit it like Google does.
            if !weekdays.isEmpty, weekdays != [startWeekday] {
                parts.append("BYDAY=" + weekdays.sorted().map(\.code).joined(separator: ","))
            }
        case .monthly:
            let position = MonthlyWeekdayPosition(of: startDate, calendar: calendar)
            switch Self.resolved(monthlyPattern, for: position) {
            case .dayOfMonth:
                break
            case .weekdayOfMonth:
                parts.append("BYDAY=\(position.ordinal)\(position.weekday.code)")
            case .lastWeekdayOfMonth:
                parts.append("BYDAY=-1\(position.weekday.code)")
            }
        case .none, .daily, .yearly:
            break
        }
        switch end {
        case .never:
            break
        case .afterOccurrences:
            let count = min(max(occurrenceCount, Self.occurrenceRange.lowerBound), Self.occurrenceRange.upperBound)
            parts.append("COUNT=\(count)")
        case .onDate:
            parts.append("UNTIL=\(untilValue(isAllDay: isAllDay, calendar: calendar))")
        }
        return "RRULE:" + parts.joined(separator: ";")
    }

    /// UNTIL must match the start's value type: a plain date for all-day events, otherwise a UTC
    /// timestamp. Timed series use the last second of the chosen local day so that day is included.
    private func untilValue(isAllDay: Bool, calendar: Calendar) -> String {
        let formatter = Self.untilFormatter()
        if isAllDay {
            formatter.timeZone = calendar.timeZone
            formatter.dateFormat = "yyyyMMdd"
            return formatter.string(from: endDate)
        }
        let startOfDay = calendar.startOfDay(for: endDate)
        let endOfDay = calendar.date(byAdding: DateComponents(day: 1, second: -1), to: startOfDay) ?? endDate
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return formatter.string(from: endOfDay)
    }

    /// Reads UNTIL back as the local day it ends on (date, UTC timestamp, or floating time).
    private static func untilDate(from value: String, calendar: Calendar) -> Date? {
        let formatter = untilFormatter()
        let attempts: [(format: String, timeZone: TimeZone?)] = [
            ("yyyyMMdd'T'HHmmss'Z'", TimeZone(identifier: "UTC")),
            ("yyyyMMdd'T'HHmmss", calendar.timeZone),
            ("yyyyMMdd", calendar.timeZone),
        ]
        for attempt in attempts {
            formatter.dateFormat = attempt.format
            formatter.timeZone = attempt.timeZone
            if let date = formatter.date(from: value) {
                return calendar.startOfDay(for: date)
            }
        }
        return nil
    }

    private static func untilFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        return formatter
    }

    // MARK: Summary

    /// Google-style description, e.g. "Every 2 weeks on Mon, Wed, until Jan 5, 2027".
    func summary(startDate: Date, calendar: Calendar = .current) -> String {
        guard repeats else {
            return "Does not repeat"
        }
        let base = frequencySummary(startDate: startDate, calendar: calendar)
        switch end {
        case .never:
            return base
        case .afterOccurrences:
            return "\(base), \(occurrenceCount) time\(occurrenceCount == 1 ? "" : "s")"
        case .onDate:
            let formatter = DateFormatter()
            formatter.calendar = calendar
            formatter.dateStyle = .medium
            formatter.timeStyle = .none
            return "\(base), until \(formatter.string(from: endDate))"
        }
    }

    private func frequencySummary(startDate: Date, calendar: Calendar) -> String {
        let every = interval == 1 ? nil : "Every \(interval) \(frequency.unitTitle(count: interval))"
        switch frequency {
        case .none:
            return "Does not repeat"
        case .daily:
            return every ?? "Daily"
        case .weekly:
            let days = weekdays.isEmpty ? [MeetingWeekday(of: startDate, calendar: calendar)] : weekdays.sorted()
            if interval == 1, Set(days) == MeetingWeekday.workweek {
                return "Every weekday (Mon–Fri)"
            }
            let dayList = days.count == 1
                ? days[0].name(calendar: calendar)
                : days.map { $0.shortName(calendar: calendar) }.joined(separator: ", ")
            return "\(every ?? "Weekly") on \(dayList)"
        case .monthly:
            return "\(every ?? "Monthly") \(monthlyPatternTitle(monthlyPattern, startDate: startDate, calendar: calendar))"
        case .yearly:
            let formatter = DateFormatter()
            formatter.calendar = calendar
            formatter.setLocalizedDateFormatFromTemplate("MMMMd")
            return "\(every ?? "Annually") on \(formatter.string(from: startDate))"
        }
    }

    /// "on day 24", "on the fourth Thursday", or "on the last Thursday" for `startDate`.
    func monthlyPatternTitle(_ pattern: MeetingMonthlyPattern, startDate: Date, calendar: Calendar = .current) -> String {
        let position = MonthlyWeekdayPosition(of: startDate, calendar: calendar)
        switch Self.resolved(pattern, for: position) {
        case .dayOfMonth:
            return "on day \(calendar.component(.day, from: startDate))"
        case .weekdayOfMonth:
            return "on the \(position.ordinalName) \(position.weekday.name(calendar: calendar))"
        case .lastWeekdayOfMonth:
            return "on the last \(position.weekday.name(calendar: calendar))"
        }
    }

    /// The pattern the start date can actually satisfy. Moving the start can invalidate the chosen
    /// one (a fifth weekday has no ordinal rule; a non-final weekday isn't "last"), so fall back to
    /// the other weekday form, keeping the rule consistent with the first meeting.
    private static func resolved(_ pattern: MeetingMonthlyPattern, for position: MonthlyWeekdayPosition) -> MeetingMonthlyPattern {
        switch pattern {
        case .dayOfMonth:
            return .dayOfMonth
        case .weekdayOfMonth:
            return position.supportsOrdinal ? .weekdayOfMonth : .lastWeekdayOfMonth
        case .lastWeekdayOfMonth:
            return position.isLast ? .lastWeekdayOfMonth : .weekdayOfMonth
        }
    }

    /// Monthly choices Google offers for this start date.
    static func monthlyPatterns(startDate: Date, calendar: Calendar = .current) -> [MeetingMonthlyPattern] {
        let position = MonthlyWeekdayPosition(of: startDate, calendar: calendar)
        var patterns: [MeetingMonthlyPattern] = [.dayOfMonth]
        if position.supportsOrdinal {
            patterns.append(.weekdayOfMonth)
        }
        if position.isLast {
            patterns.append(.lastWeekdayOfMonth)
        }
        return patterns
    }
}


// Kept in an extension so the struct keeps its memberwise initializer.
extension MeetingRecurrence {
    /// Parses a Google RRULE line. Returns nil for rules this editor can't represent faithfully
    /// (e.g. BYMONTH, BYSETPOS, several monthly days), so callers can keep them untouched.
    init?(rule: String, startDate: Date, defaultEndDate: Date, calendar: Calendar = .current) {
        guard rule.hasPrefix("RRULE:") else {
            return nil
        }
        self.init(endDate: defaultEndDate)
        var byDay: [String] = []
        for part in rule.dropFirst("RRULE:".count).split(separator: ";") {
            let pieces = part.split(separator: "=", maxSplits: 1).map(String.init)
            guard pieces.count == 2 else {
                return nil
            }
            let (key, value) = (pieces[0].uppercased(), pieces[1].uppercased())
            switch key {
            case "FREQ":
                guard let parsed = MeetingRecurrenceFrequency(rawValue: value), parsed != .none else {
                    return nil
                }
                frequency = parsed
            case "INTERVAL":
                guard let parsed = Int(value), Self.intervalRange.contains(parsed) else {
                    return nil
                }
                interval = parsed
            case "BYDAY":
                byDay = value.split(separator: ",").map(String.init)
            case "COUNT":
                guard let parsed = Int(value), Self.occurrenceRange.contains(parsed) else {
                    return nil
                }
                end = .afterOccurrences
                occurrenceCount = parsed
            case "UNTIL":
                guard let parsed = Self.untilDate(from: value, calendar: calendar) else {
                    return nil
                }
                end = .onDate
                endDate = parsed
            case "WKST":
                // Only affects multi-week intervals' week boundaries; Google defaults it too.
                break
            default:
                return nil
            }
        }
        guard repeats, applyByDay(byDay, startDate: startDate, calendar: calendar) else {
            return nil
        }
    }

    /// Maps BYDAY onto the editor's options. False when the combination isn't representable.
    private mutating func applyByDay(_ byDay: [String], startDate: Date, calendar: Calendar) -> Bool {
        guard !byDay.isEmpty else {
            return true
        }
        switch frequency {
        case .weekly:
            let days = byDay.compactMap(MeetingWeekday.init(code:))
            guard days.count == byDay.count else {
                return false
            }
            weekdays = Set(days)
            return true
        case .monthly:
            // The rule must describe the start's own weekday position, since it's derived from it.
            let position = MonthlyWeekdayPosition(of: startDate, calendar: calendar)
            guard byDay.count == 1 else {
                return false
            }
            if byDay[0] == "-1\(position.weekday.code)", position.isLast {
                monthlyPattern = .lastWeekdayOfMonth
                return true
            }
            if byDay[0] == "\(position.ordinal)\(position.weekday.code)", position.supportsOrdinal {
                monthlyPattern = .weekdayOfMonth
                return true
            }
            return false
        case .none, .daily, .yearly:
            return false
        }
    }
}


/// Everything the New Meeting sheet collects before it is sent to Google Calendar.
struct MeetingDraft: Equatable {
    var title = ""
    var startDate: Date
    var endDate: Date
    var isAllDay = false
    var guestEmails: [String] = []
    var rooms: [MeetingRoom] = []
    var location = ""
    var notes = ""
    var addsGoogleMeet = true
    var sendsInvitations = true
    /// Read-only so changes go through `setRecurrence(_:)`, which tracks whether an existing
    /// series' rule was replaced.
    private(set) var recurrence: MeetingRecurrence
    var timeZone: TimeZone = .current
    /// `recurrence` lines of the series being edited, kept so EXDATE/RDATE exceptions survive a
    /// rule change and an unsupported rule can be left exactly as it was.
    private(set) var originalRecurrenceLines: [String] = []
    /// True while an existing rule this editor can't represent is left untouched.
    private(set) var keepsOriginalRecurrence = false
    private var originalRule: String?

    /// Defaults to the next half hour for 30 minutes, matching Google Calendar's quick-create.
    init(now: Date = Date(), calendar: Calendar = .current) {
        let wholeMinute = calendar.dateInterval(of: .minute, for: now)?.start ?? now
        let minute = calendar.component(.minute, from: wholeMinute)
        let minutesToNextSlot = minute < 30 ? 30 - minute : 60 - minute
        let start = calendar.date(byAdding: .minute, value: minutesToNextSlot, to: wholeMinute) ?? now
        startDate = start
        endDate = start.addingTimeInterval(30 * 60)
        recurrence = MeetingRecurrence(endDate: calendar.date(byAdding: .month, value: 1, to: start) ?? start)
    }

    /// Seeds the editor with fields the calendar API makes available for an existing meeting.
    init(event: GoogleCalendarEvent, calendar: Calendar = .current) {
        title = event.title
        startDate = event.startDate
        endDate = event.isAllDay
            ? calendar.date(byAdding: .day, value: -1, to: event.endDate) ?? event.endDate
            : event.endDate
        isAllDay = event.isAllDay
        guestEmails = event.attendees
            .filter { !$0.isResource && !$0.isSelf }
            .map(\.email)
        rooms = event.attendees
            .filter(\.isResource)
            .map { MeetingRoom(email: $0.email, name: $0.name) }
        location = event.location ?? ""
        notes = event.notes ?? ""
        let defaultEndDate = calendar.date(byAdding: .month, value: 1, to: startDate) ?? startDate
        originalRecurrenceLines = event.recurrence
        let rules = event.recurrence.filter { $0.hasPrefix("RRULE:") }
        if rules.isEmpty {
            recurrence = MeetingRecurrence(endDate: defaultEndDate)
        } else if rules.count == 1,
                  let parsed = MeetingRecurrence(rule: rules[0], startDate: startDate, defaultEndDate: defaultEndDate, calendar: calendar) {
            recurrence = parsed
        } else {
            recurrence = MeetingRecurrence(endDate: defaultEndDate)
            keepsOriginalRecurrence = true
        }
        originalRule = recurrence.rule(startDate: startDate, isAllDay: isAllDay, calendar: calendar)
    }

    /// Applies a preset or Custom rule, replacing any rule the editor couldn't represent.
    mutating func setRecurrence(_ newRecurrence: MeetingRecurrence) {
        recurrence = newRecurrence
        keepsOriginalRecurrence = false
    }

    /// The Google Calendar repeat preset choices for the current start date.
    func recurrencePresets(calendar: Calendar = .current) -> [MeetingRecurrence] {
        MeetingRecurrence.presets(startDate: startDate, endDate: recurrence.endDate, calendar: calendar)
    }

    var recurrenceSummary: String {
        keepsOriginalRecurrence ? "Custom rule from Google Calendar" : recurrence.summary(startDate: startDate)
    }

    /// Rule lines for a new meeting.
    func recurrenceLinesForInsert(calendar: Calendar = .current) -> [String]? {
        recurrence.rule(startDate: startDate, isAllDay: isAllDay, calendar: calendar).map { [$0] }
    }

    /// Rule lines for an update, or nil to leave the event's recurrence untouched. Exceptions
    /// (EXDATE/RDATE) are kept when the rule changes, so deleted occurrences stay deleted.
    func recurrenceLinesForUpdate(calendar: Calendar = .current) -> [String]? {
        guard !keepsOriginalRecurrence else {
            return nil
        }
        let newRule = recurrence.rule(startDate: startDate, isAllDay: isAllDay, calendar: calendar)
        guard newRule != originalRule else {
            return nil
        }
        guard let newRule else {
            // Empty array turns the series back into a single meeting.
            return []
        }
        return [newRule] + originalRecurrenceLines.filter { !$0.hasPrefix("RRULE:") }
    }

    var trimmedTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var canSendInvitations: Bool {
        !guestEmails.isEmpty
    }

    /// Moves the start while keeping the meeting length, like Google Calendar's editor.
    mutating func moveStart(to newStart: Date) {
        let length = max(endDate.timeIntervalSince(startDate), 0)
        startDate = newStart
        endDate = newStart.addingTimeInterval(length)
    }

    /// Time span used for free/busy lookups. All-day meetings cover their whole days.
    func occupiedInterval(calendar: Calendar = .current) -> DateInterval {
        guard isAllDay else {
            return DateInterval(start: startDate, end: max(endDate, startDate))
        }
        let start = calendar.startOfDay(for: startDate)
        let lastDay = calendar.startOfDay(for: max(endDate, startDate))
        let end = calendar.date(byAdding: .day, value: 1, to: lastDay) ?? lastDay
        return DateInterval(start: start, end: end)
    }

    func validationMessage(calendar: Calendar = .current) -> String? {
        if isAllDay {
            if calendar.startOfDay(for: endDate) < calendar.startOfDay(for: startDate) {
                return "The meeting must end on or after the day it starts."
            }
        } else if endDate <= startDate {
            return "The meeting must end after it starts."
        }
        if recurrence.repeats, recurrence.end == .onDate,
           calendar.startOfDay(for: recurrence.endDate) < calendar.startOfDay(for: startDate) {
            return "The repeat end date must be on or after the first meeting."
        }
        return nil
    }

    func hasGuest(_ email: String) -> Bool {
        guestEmails.contains { $0.caseInsensitiveCompare(email) == .orderedSame }
    }

    /// Adds each address in `input` (separated by commas, semicolons, or whitespace) that is not
    /// already a guest. Returns the tokens that were not valid email addresses.
    @discardableResult
    mutating func addGuests(from input: String) -> [String] {
        let separators = CharacterSet(charactersIn: ",;").union(.whitespacesAndNewlines)
        var rejected: [String] = []
        for token in input.components(separatedBy: separators) where !token.isEmpty {
            guard token.contains("@") else {
                rejected.append(token)
                continue
            }
            if !hasGuest(token) {
                guestEmails.append(token)
            }
        }
        return rejected
    }

    mutating func removeGuest(_ email: String) {
        guestEmails.removeAll { $0.caseInsensitiveCompare(email) == .orderedSame }
    }

    /// Books the room and, like Google Calendar, uses its name as the location.
    mutating func addRoom(_ room: MeetingRoom) {
        if !rooms.contains(room) {
            rooms.append(room)
        }
        location = room.name
    }

    mutating func removeRoom(_ room: MeetingRoom) {
        rooms.removeAll { $0 == room }
        if location == room.name {
            location = rooms.last?.name ?? ""
        }
    }

    /// Guests and rooms, for free/busy lookups.
    var availabilityEmails: [String] {
        guestEmails + rooms.map(\.email)
    }
}


/// Free/busy result for one guest over the draft meeting's time span.
enum GuestAvailability: Equatable {
    case free
    case busy([DateInterval])
    case unknown(String)
}

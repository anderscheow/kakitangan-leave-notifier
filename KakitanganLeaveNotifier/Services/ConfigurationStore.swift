import Foundation
import Security


enum AppVisibility: String, Codable, CaseIterable, Identifiable {
    case menuBarAndDock
    case menuBarOnly
    case dockOnly

    var id: String {
        rawValue
    }

    var showsInMenuBar: Bool {
        self != .dockOnly
    }

    var showsInDock: Bool {
        self != .menuBarOnly
    }
}


struct NotificationTime: Codable, Equatable, Hashable, Identifiable, Comparable {
    let id: UUID
    let hour: Int
    let minute: Int

    init(id: UUID = UUID(), hour: Int, minute: Int) throws {
        guard (0...23).contains(hour), (0...59).contains(minute) else {
            throw NotifierError.invalidNotificationTimes
        }
        self.id = id
        self.hour = hour
        self.minute = minute
    }

    static let defaultTime = NotificationTime(uncheckedHour: 9, minute: 0)

    static func < (lhs: NotificationTime, rhs: NotificationTime) -> Bool {
        lhs.minutesSinceMidnight < rhs.minutesSinceMidnight
    }

    var minutesSinceMidnight: Int {
        (hour * 60) + minute
    }

    private init(uncheckedHour: Int, minute: Int) {
        id = UUID()
        hour = uncheckedHour
        self.minute = minute
    }
}


struct NotifierAccountConfiguration: Codable, Equatable, Identifiable {
    let id: UUID
    let accountEmail: String
    let monitoredEmails: [String]

    init(
        id: UUID = UUID(),
        accountEmail: String,
        monitoredEmails: [String],
    ) throws {
        let normalizedAccountEmail = accountEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedMonitoredEmails = Array(Set(monitoredEmails.map { $0.lowercased() })).sorted()
        guard normalizedAccountEmail.contains("@") else {
            throw NotifierError.invalidAccountEmail
        }
        guard !normalizedMonitoredEmails.isEmpty, normalizedMonitoredEmails.allSatisfy({ $0.contains("@") }) else {
            throw NotifierError.invalidMonitoredEmails
        }

        self.id = id
        self.accountEmail = normalizedAccountEmail
        self.monitoredEmails = normalizedMonitoredEmails
    }

    var isComplete: Bool {
        accountEmail.contains("@")
            && !monitoredEmails.isEmpty
            && monitoredEmails.allSatisfy { $0.contains("@") }
    }
}


struct NotifierConfiguration: Codable, Equatable {
    let accounts: [NotifierAccountConfiguration]
    let selectedAccountID: UUID?
    let daysAhead: Int
    let notificationTimes: [NotificationTime]
    let runAtLogin: Bool
    let appVisibility: AppVisibility
    let googleCalendar: GoogleCalendarConfiguration

    init(
        accounts: [NotifierAccountConfiguration],
        selectedAccountID: UUID?,
        daysAhead: Int,
        notificationTimes: [NotificationTime] = [.defaultTime],
        runAtLogin: Bool = true,
        appVisibility: AppVisibility = .menuBarAndDock,
        googleCalendar: GoogleCalendarConfiguration = GoogleCalendarConfiguration(),
    ) throws {
        let normalizedNotificationTimes = notificationTimes.sorted()
        guard !accounts.isEmpty, accounts.allSatisfy(\.isComplete) else {
            throw NotifierError.invalidAccountConfiguration
        }
        guard (0...365).contains(daysAhead) else {
            throw NotifierError.invalidDaysAhead
        }
        guard Set(normalizedNotificationTimes.map(\.minutesSinceMidnight)).count == normalizedNotificationTimes.count else {
            throw NotifierError.invalidNotificationTimes
        }

        self.accounts = accounts
        self.selectedAccountID = selectedAccountID.flatMap { id in accounts.contains { $0.id == id } ? id : nil } ?? accounts.first?.id
        self.daysAhead = daysAhead
        self.notificationTimes = normalizedNotificationTimes
        self.runAtLogin = runAtLogin
        self.appVisibility = appVisibility
        self.googleCalendar = googleCalendar
    }

    static let empty = NotifierConfiguration(
        // No placeholder account: accounts are only created through the sign-in dialog.
        uncheckedAccounts: [],
        selectedAccountID: nil,
        daysAhead: 7,
        notificationTimes: [.defaultTime],
        runAtLogin: true,
        appVisibility: .menuBarAndDock,
        googleCalendar: GoogleCalendarConfiguration(),
    )

    private init(
        uncheckedAccounts accounts: [NotifierAccountConfiguration],
        selectedAccountID: UUID?,
        daysAhead: Int,
        notificationTimes: [NotificationTime],
        runAtLogin: Bool,
        appVisibility: AppVisibility,
        googleCalendar: GoogleCalendarConfiguration,
    ) {
        self.accounts = accounts
        self.selectedAccountID = selectedAccountID
        self.daysAhead = daysAhead
        self.notificationTimes = notificationTimes
        self.runAtLogin = runAtLogin
        self.appVisibility = appVisibility
        self.googleCalendar = googleCalendar
    }

    var isComplete: Bool {
        !accounts.isEmpty
            && accounts.allSatisfy(\.isComplete)
            && (0...365).contains(daysAhead)
    }

    func replacingGoogleCalendar(_ googleCalendar: GoogleCalendarConfiguration) -> NotifierConfiguration {
        NotifierConfiguration(
            uncheckedAccounts: accounts,
            selectedAccountID: selectedAccountID,
            daysAhead: daysAhead,
            notificationTimes: notificationTimes,
            runAtLogin: runAtLogin,
            appVisibility: appVisibility,
            googleCalendar: googleCalendar,
        )
    }

    var hasAutomatedCheck: Bool {
        !notificationTimes.isEmpty || runAtLogin
    }

    private enum CodingKeys: String, CodingKey {
        case accounts
        case selectedAccountID
        case accountEmail
        case monitoredEmails
        case daysAhead
        case notificationTimes
        case runAtLogin
        case appVisibility
        case googleCalendar
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let accounts: [NotifierAccountConfiguration]
        let selectedAccountID: UUID?
        if let savedAccounts = try container.decodeIfPresent([NotifierAccountConfiguration].self, forKey: .accounts) {
            accounts = savedAccounts
            selectedAccountID = try container.decodeIfPresent(UUID.self, forKey: .selectedAccountID)
        } else {
            let legacyAccount = try NotifierAccountConfiguration(
                accountEmail: container.decode(String.self, forKey: .accountEmail),
                monitoredEmails: container.decode([String].self, forKey: .monitoredEmails),
            )
            accounts = [legacyAccount]
            selectedAccountID = legacyAccount.id
        }
        try self.init(
            accounts: accounts,
            selectedAccountID: selectedAccountID,
            daysAhead: container.decode(Int.self, forKey: .daysAhead),
            notificationTimes: container.decodeIfPresent([NotificationTime].self, forKey: .notificationTimes) ?? [.defaultTime],
            runAtLogin: container.decodeIfPresent(Bool.self, forKey: .runAtLogin) ?? true,
            appVisibility: container.decodeIfPresent(AppVisibility.self, forKey: .appVisibility) ?? .menuBarAndDock,
            googleCalendar: container.decodeIfPresent(GoogleCalendarConfiguration.self, forKey: .googleCalendar) ?? GoogleCalendarConfiguration(),
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(accounts, forKey: .accounts)
        try container.encode(selectedAccountID, forKey: .selectedAccountID)
        try container.encode(daysAhead, forKey: .daysAhead)
        try container.encode(notificationTimes, forKey: .notificationTimes)
        try container.encode(runAtLogin, forKey: .runAtLogin)
        try container.encode(appVisibility, forKey: .appVisibility)
        try container.encode(googleCalendar, forKey: .googleCalendar)
    }
}


final class ConfigurationStore {
    private let key = "notifierConfiguration"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> NotifierConfiguration {
        guard let data = defaults.data(forKey: key) else {
            return .empty
        }
        return (try? JSONDecoder().decode(NotifierConfiguration.self, from: data)) ?? .empty
    }

    func save(_ configuration: NotifierConfiguration) throws {
        defaults.set(try JSONEncoder().encode(configuration), forKey: key)
    }
}


enum NotifierError: LocalizedError {
    case invalidAccountEmail
    case duplicateAccount
    case invalidAccount(id: UUID, label: String, reason: String)
    case invalidMonitoredEmails
    case invalidDaysAhead
    case invalidNotificationTimes
    case invalidMeetingReminder
    case invalidAccountConfiguration
    case notificationTimesRequired
    case automatedCheckNotConfigured
    case passwordNotConfigured
    case authenticationFailed
    case leaveRequestFailed
    case employeeRequestFailed
    case notificationPermissionDenied
    case unsupportedMacOS
    case launchAgentFailed
    case keychainAccessFailed(status: OSStatus)
    case secretNotConfigured
    case googleCalendarNotConfigured
    case googleCalendarAuthenticationFailed
    case googleCalendarOAuthDenied(String)
    case googleCalendarRequestFailed
    case googleCalendarRequestFailedDetail(String)
    case googleCalendarResponseDecodingFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidAccountEmail:
            return "Enter a valid Kakitangan login email."
        case .duplicateAccount:
            return "This Kakitangan account has already been added."
        case let .invalidAccount(_, label, reason):
            return "\(label): \(reason)"
        case .invalidMonitoredEmails:
            return "Enter at least one valid employee email to monitor."
        case .invalidDaysAhead:
            return "The look-ahead window must be between 0 and 365 days."
        case .invalidNotificationTimes:
            return "Notification times must be valid and cannot be duplicated."
        case .invalidMeetingReminder:
            return "Meeting reminders must be between now and 30 days before a meeting."
        case .invalidAccountConfiguration:
            return "Add at least one complete Kakitangan account with people to monitor."
        case .notificationTimesRequired:
            return "Add at least one weekday notification time before enabling the schedule."
        case .automatedCheckNotConfigured:
            return "Add a weekday time or enable Check at sign-in before enabling automatic checks."
        case .passwordNotConfigured:
            return "Enter and save the Kakitangan password first."
        case .authenticationFailed:
            return "Kakitangan authentication failed. Check the saved account and password."
        case .leaveRequestFailed:
            return "Kakitangan leave data could not be retrieved."
        case .employeeRequestFailed:
            return "The managed employee list could not be retrieved from Kakitangan."
        case .notificationPermissionDenied:
            return "Allow notifications for Kakitangan Companion in System Settings."
        case .unsupportedMacOS:
            return "Time Sensitive notifications require macOS 12 or later."
        case .launchAgentFailed:
            return "The weekday launch agent could not be installed."
        case let .keychainAccessFailed(status):
            let detail = SecCopyErrorMessageString(status, nil) as String? ?? "Unknown keychain error."
            return "The keychain denied access (error \(status): \(detail))."
        case .secretNotConfigured:
            return "The secure token is not saved in Keychain."
        case .googleCalendarNotConfigured:
            return "Add the Firebase GoogleService-Info.plist to the app before connecting Calendar."
        case .googleCalendarAuthenticationFailed:
            return "Google Calendar authentication failed. Check the OAuth client and try again."
        case let .googleCalendarOAuthDenied(reason):
            return "Google Calendar was not connected: \(reason)."
        case .googleCalendarRequestFailed:
            return "Google Calendar meetings could not be retrieved."
        case let .googleCalendarRequestFailedDetail(detail):
            return "Google Calendar request failed: \(detail)"
        case let .googleCalendarResponseDecodingFailed(detail):
            return "Google Calendar returned meetings in an unexpected format: \(detail)"
        }
    }
}

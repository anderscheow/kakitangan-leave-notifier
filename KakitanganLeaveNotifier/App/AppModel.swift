import AppKit
import Foundation
import ServiceManagement


enum AppScreen: Equatable {
    case setup
    case dashboard
    case editing
}


enum LoginItemStatus: Equatable {
    case enabled
    case disabled
    case requiresApproval
    case unavailable
    case notFound
}


struct MonitoredEmail: Identifiable, Equatable {
    let id: UUID
    var address: String

    init(id: UUID = UUID(), address: String) {
        self.id = id
        self.address = address
    }
}


struct MonitoredAccount: Identifiable, Equatable {
    let id: UUID
    var accountEmail: String
    var password: String
    var monitoredEmails: [MonitoredEmail]
    var managedEmployees: [ManagedEmployee]
    var employeeLoadError: String?
    /// Whether Keychain holds a password for the current `accountEmail`, so the UI can tell if
    /// employees can be loaded without querying Keychain on every render.
    var hasSavedPassword: Bool
    /// Set once the managed-employee fetch succeeds, so an account that genuinely manages nobody
    /// isn't refetched every time the picker appears.
    var hasLoadedEmployees: Bool

    init(
        id: UUID = UUID(),
        accountEmail: String,
        password: String = "",
        monitoredEmails: [MonitoredEmail] = [],
        managedEmployees: [ManagedEmployee] = [],
        employeeLoadError: String? = nil,
        hasSavedPassword: Bool = false,
        hasLoadedEmployees: Bool = false,
    ) {
        self.id = id
        self.accountEmail = accountEmail
        self.password = password
        self.monitoredEmails = monitoredEmails
        self.managedEmployees = managedEmployees
        self.employeeLoadError = employeeLoadError
        self.hasSavedPassword = hasSavedPassword
        self.hasLoadedEmployees = hasLoadedEmployees
    }

    var normalizedAccountEmail: String {
        accountEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var hasValidAccountEmail: Bool {
        normalizedAccountEmail.contains("@")
    }

    /// Employees can only be fetched once there is a usable email and a password to log in with.
    var canLoadEmployees: Bool {
        hasValidAccountEmail && (!password.isEmpty || hasSavedPassword)
    }
}


enum DashboardSection: String, CaseIterable, Identifiable {
    case overview = "Overview"
    case meetings = "Meetings"
    case leave = "Leave"

    var id: String { rawValue }
}


/// Navigation requested from outside the window (status-bar menu, main menu).
enum SettingsSection: String, CaseIterable, Identifiable {
    case account = "Account"
    case calendar = "Calendar"
    case notifications = "Notifications"
    case general = "General"

    var id: String { rawValue }
}


enum DashboardRequest: Equatable {
    case section(DashboardSection)
    case settings(SettingsSection)
    case newMeeting

    static let userInfoKey = "dashboardRequest"
}


extension Notification.Name {
    static let appVisibilityDidChange = Notification.Name("com.kakitangan.leave-notifier.app-visibility-did-change")
    static let openSettingsRequested = Notification.Name("com.kakitangan.leave-notifier.open-settings-requested")
    static let dashboardRequested = Notification.Name("com.kakitangan.leave-notifier.dashboard-requested")
}


/// Applies the Dock/menu-bar activation policy from the configured visibility, promoting to
/// `.regular` whenever a titled window is on screen so the Dock icon appears while a window shows.
@MainActor
@discardableResult
func applyEffectiveActivationPolicy(for visibility: AppVisibility) -> Bool {
    let hasVisibleWindow = NSApp.windows.contains { window in
        window.isVisible && window.styleMask.contains(.titled)
    }
    let policy: NSApplication.ActivationPolicy = visibility.showsInDock || hasVisibleWindow ? .regular : .accessory
    guard NSApp.activationPolicy() != policy else {
        return true
    }
    return NSApp.setActivationPolicy(policy)
}


@MainActor
final class AppModel: ObservableObject {
    @Published var accounts: [MonitoredAccount]
    @Published var selectedAccountID: UUID?
    @Published var daysAhead: Int
    @Published var notificationTimes: [NotificationTime]
    @Published var runAtLogin: Bool
    @Published var appVisibility: AppVisibility
    @Published var googleCalendar: GoogleCalendarConfiguration
    @Published var calendarEvents: [GoogleCalendarEvent] = []
    @Published var calendarLastRefreshDate: Date?
    @Published var lastCancelledMeetingCount: Int = 0
    @Published var isConnectingGoogleCalendar: Bool = false
    @Published var isRefreshingCalendar: Bool = false
    /// Events with an RSVP update in flight, so their reply buttons can show progress and avoid double sends.
    @Published private(set) var respondingEventIDs: Set<String> = []
    /// Events with a deletion in flight, so they cannot be deleted twice.
    @Published private(set) var deletingEventIDs: Set<String> = []
    /// Events with an edit in flight, so their controls cannot submit stale changes.
    @Published private(set) var updatingEventIDs: Set<String> = []
    @Published var editingMeeting: GoogleCalendarEvent?
    @Published var dashboardSection: DashboardSection = .overview
    @Published var settingsSection: SettingsSection = .account
    @Published var isPresentingNewMeeting: Bool = false
    @Published private(set) var isCreatingMeeting: Bool = false
    @Published var statusMessage: String = ""
    @Published var isChecking: Bool = false
    @Published var isRefreshing: Bool = false
    @Published private(set) var latestReport: LeaveReport?
    @Published var isLoadingEmployees: Bool = false
    @Published var isInstallingSchedule: Bool = false
    @Published var isRequestingPermission: Bool = false
    @Published private(set) var screen: AppScreen
    @Published private(set) var notificationPermission: NotificationPermissionStatus = .notDetermined
    @Published private(set) var isWeekdayScheduleInstalled: Bool
    @Published private(set) var needsScheduleRefresh: Bool
    @Published private(set) var loginItemStatus: LoginItemStatus = .unavailable

    private let configurationStore = ConfigurationStore()
    private let keychainStore = KeychainStore()
    private var knownCalendarEventIDs: Set<String> = []
    private var alertedCancelledEventIDs: Set<String> = []
    private var openSettingsObserver: NSObjectProtocol?

    /// Cached for the session so reopening New Meeting doesn't refetch history.
    let meetingSuggestions = MeetingSuggestionStore()

    init() {
        let configuration = configurationStore.load()
        let loadedAccounts = Self.monitoredAccounts(from: configuration.accounts)
        accounts = loadedAccounts
        selectedAccountID = configuration.selectedAccountID ?? loadedAccounts.first?.id
        daysAhead = configuration.daysAhead
        notificationTimes = configuration.notificationTimes
        runAtLogin = configuration.runAtLogin
        appVisibility = configuration.appVisibility
        var loadedGoogleCalendar = configuration.googleCalendar
        loadedGoogleCalendar.clientID = GoogleCalendarConfiguration.bundleClientID
        googleCalendar = loadedGoogleCalendar
        let scheduleInstalled = LaunchAgentService.isWeekdayScheduleInstalled
        isWeekdayScheduleInstalled = scheduleInstalled
        needsScheduleRefresh = scheduleInstalled && !LaunchAgentService.isScheduleCurrent(
            times: configuration.notificationTimes,
            runAtLogin: configuration.runAtLogin,
        )
        let savedPasswordsReady = configuration.accounts.allSatisfy { KeychainStore().hasPassword(account: $0.accountEmail) }
        screen = configuration.isComplete && savedPasswordsReady
            ? .dashboard
            : .setup
        _ = applyAppVisibility()
        refreshLoginItemStatus()

        openSettingsObserver = NotificationCenter.default.addObserver(
            forName: .openSettingsRequested,
            object: nil,
            queue: .main,
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.beginEditing()
            }
        }

        Task {
            await refreshNotificationPermission()
        }
    }

    deinit {
        if let openSettingsObserver {
            NotificationCenter.default.removeObserver(openSettingsObserver)
        }
    }

    var monitoredEmployeeCount: Int {
        accounts.reduce(0) { $0 + normalizedMonitoredEmails(for: $1).count }
    }

    var configuredAccountCount: Int {
        accounts.filter { !$0.accountEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
    }

    var selectedAccountIndex: Int? {
        guard let selectedAccountID else {
            return accounts.indices.first
        }
        return accounts.firstIndex { $0.id == selectedAccountID } ?? accounts.indices.first
    }

    var selectedAccount: MonitoredAccount? {
        guard let selectedAccountIndex else {
            return nil
        }
        return accounts[selectedAccountIndex]
    }

    var selectedAccountEmail: String {
        selectedAccount?.accountEmail ?? ""
    }

    var selectedAccountMonitoredEmployeeCount: Int {
        selectedAccount.map { normalizedMonitoredEmails(for: $0).count } ?? 0
    }

    var normalizedMonitoredEmails: [String] {
        guard let selectedAccount else {
            return []
        }
        return normalizedMonitoredEmails(for: selectedAccount)
    }

    private func normalizedMonitoredEmails(for account: MonitoredAccount) -> [String] {
        account.monitoredEmails
            .map { $0.address.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    var isEditing: Bool {
        screen == .editing
    }

    var hasNotificationTimes: Bool {
        !notificationTimes.isEmpty
    }

    var hasAutomatedCheck: Bool {
        hasNotificationTimes || runAtLogin
    }

    var isGoogleCalendarConnected: Bool {
        !googleCalendar.ownerEmail.isEmpty || GoogleCalendarService().hasPreviousSignIn
    }

    var upcomingMeetingCount: Int {
        calendarEvents.filter { !$0.isCancelled }.count
    }

    var cancelledMeetingCount: Int {
        calendarEvents.filter(\.isCancelled).count
    }

    var confirmedCalendarEvents: [GoogleCalendarEvent] {
        calendarEvents.filter { !$0.isCancelled }
    }

    var cancelledCalendarEvents: [GoogleCalendarEvent] {
        calendarEvents.filter(\.isCancelled)
    }

    var meetingReminderSummary: String {
        guard !googleCalendar.reminderLeadTimes.isEmpty else {
            return "No meeting reminders"
        }
        return googleCalendar.reminderLeadTimes.sorted().map { reminder in
            switch reminder.minutes {
            case 0:
                return "Start"
            case 1..<60:
                return "\(reminder.minutes)m"
            case 60:
                return "1h"
            case 61..<1_440 where reminder.minutes % 60 == 0:
                return "\(reminder.minutes / 60)h"
            case 1_440:
                return "1d"
            case 1_441... where reminder.minutes % 1_440 == 0:
                return "\(reminder.minutes / 1_440)d"
            default:
                return "\(reminder.minutes)m"
            }
        }.joined(separator: ", ")
    }

    var googleCalendarOwnerLabel: String {
        googleCalendar.ownerEmail.isEmpty ? "Not connected" : googleCalendar.ownerEmail
    }

    var isOpenAtLoginEnabled: Bool {
        loginItemStatus == .enabled
    }

    var canConfigureOpenAtLogin: Bool {
        loginItemStatus != .unavailable
    }

    var notificationScheduleSummary: String {
        notificationTimes
            .sorted()
            .map { time in
                Self.timeFormatter.string(from: date(for: time))
            }
            .joined(separator: ", ")
    }

    func saveSetup() {
        do {
            let configuration = try persistConfiguration(requiresPassword: true)
            if isWeekdayScheduleInstalled {
                if !configuration.hasAutomatedCheck {
                    try LaunchAgentService.uninstallWeekdaySchedule()
                } else {
                    try LaunchAgentService.installWeekdaySchedule(
                        times: configuration.notificationTimes,
                        runAtLogin: configuration.runAtLogin,
                    )
                }
                isWeekdayScheduleInstalled = LaunchAgentService.isWeekdayScheduleInstalled
                needsScheduleRefresh = isWeekdayScheduleInstalled && !LaunchAgentService.isScheduleCurrent(
                    times: configuration.notificationTimes,
                    runAtLogin: configuration.runAtLogin,
                )
            }
            screen = .dashboard
            statusMessage = !configuration.hasAutomatedCheck
                ? "Settings saved. Automatic leave checks are disabled."
                : "Settings saved securely."
        } catch {
            showConfigurationError(error)
        }
    }

    /// Shows a configuration error and, when it belongs to one account, jumps to that account so
    /// the person can see which login needs fixing instead of guessing among several.
    private func showConfigurationError(_ error: Error) {
        if case let .invalidAccount(id, _, _) = error as? NotifierError {
            selectedAccountID = id
            settingsSection = .account
        }
        statusMessage = error.localizedDescription
    }

    /// Opens settings on `section`, so links from the dashboard land on the relevant tab.
    func beginEditing(section: SettingsSection = .account) {
        settingsSection = section
        screen = .editing
        statusMessage = ""
    }

    func cancelEditing() {
        loadSavedConfiguration()
        screen = .dashboard
        statusMessage = "Changes discarded."
    }

    func refreshNotificationPermission() async {
        notificationPermission = await NotificationService.shared.permissionStatus()
    }

    func refreshLoginItemStatus() {
        guard #available(macOS 13.0, *) else {
            loginItemStatus = .unavailable
            return
        }

        switch SMAppService.mainApp.status {
        case .enabled:
            loginItemStatus = .enabled
        case .notRegistered:
            loginItemStatus = .disabled
        case .requiresApproval:
            loginItemStatus = .requiresApproval
        case .notFound:
            loginItemStatus = .notFound
        @unknown default:
            loginItemStatus = .notFound
        }
    }

    func setOpenAtLogin(_ enabled: Bool) {
        guard #available(macOS 13.0, *) else {
            loginItemStatus = .unavailable
            statusMessage = "Open at Login is available on macOS 13 or later."
            return
        }

        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refreshLoginItemStatus()
            statusMessage = enabled
                ? "Kakitangan Companion was added to Open at Login."
                : "Kakitangan Companion was removed from Open at Login."
        } catch {
            refreshLoginItemStatus()
            statusMessage = "macOS could not update Open at Login: \(error.localizedDescription)"
        }
    }

    func openLoginItemSettings() {
        guard #available(macOS 13.0, *) else {
            statusMessage = "Open at Login is available on macOS 13 or later."
            return
        }
        SMAppService.openSystemSettingsLoginItems()
    }

    func setAppVisibility(_ visibility: AppVisibility) {
        let previousVisibility = appVisibility
        appVisibility = visibility
        guard applyAppVisibility() else {
            appVisibility = previousVisibility
            statusMessage = "macOS could not update the app visibility."
            return
        }
        notifyAppVisibilityChange()
    }

    func requestNotificationPermission() async {
        isRequestingPermission = true
        defer { isRequestingPermission = false }

        do {
            notificationPermission = try await NotificationService.shared.requestPermission()
            statusMessage = "Notifications are enabled. Choose Time Sensitive and Persistent alerts in System Settings."
        } catch {
            notificationPermission = await NotificationService.shared.permissionStatus()
            statusMessage = error.localizedDescription
        }
    }

    func date(for notificationTime: NotificationTime) -> Date {
        Calendar.current.date(
            bySettingHour: notificationTime.hour,
            minute: notificationTime.minute,
            second: 0,
            of: Date(),
        ) ?? Date()
    }

    /// Loads the managed-employee list only if it hasn't been fetched yet. Used to populate the
    /// picker automatically when the settings screen appears without re-hitting the API each time.
    func loadManagedEmployeesIfNeeded() async {
        guard let selectedAccount, !selectedAccount.hasLoadedEmployees, !isLoadingEmployees else {
            return
        }
        await loadManagedEmployees()
    }

    /// Why the employee picker can't load yet, or nil when it can. Shown as guidance rather than
    /// an error, because a blank or half-typed login is a normal state while setting up.
    var managedEmployeesPrompt: String? {
        guard let selectedAccount else {
            return nil
        }
        if !selectedAccount.canLoadEmployees {
            return "No password is saved for this account. Click Change password above to sign in again."
        }
        if !selectedAccount.hasLoadedEmployees, selectedAccount.employeeLoadError == nil, !isLoadingEmployees {
            return "Click Refresh to load employees."
        }
        return nil
    }

    /// Logs in with the saved account and fetches the people this account manages, dropping anyone
    /// with a termination date so only active employees are offered for selection.
    func loadManagedEmployees() async {
        guard !isLoadingEmployees else {
            return
        }
        // The picker shows `managedEmployeesPrompt` for these cases, so there is nothing to report.
        guard let selected = selectedAccount, selected.canLoadEmployees else {
            return
        }
        isLoadingEmployees = true
        updateSelectedAccount { $0.employeeLoadError = nil }
        defer { isLoadingEmployees = false }

        let accountEmail = selected.normalizedAccountEmail
        do {
            let secret = selected.password.isEmpty ? try keychainStore.password(account: accountEmail) : selected.password
            let client = KakitanganAPIClient()
            let token = try await client.login(accountEmail: accountEmail, password: secret)
            let employees = Self.activeEmployees(from: try await client.fetchManagedEmployees(token: token))
            updateAccount(id: selected.id, ifEmailIs: accountEmail) {
                $0.managedEmployees = employees
                $0.hasLoadedEmployees = true
            }
        } catch {
            updateAccount(id: selected.id, ifEmailIs: accountEmail) { $0.employeeLoadError = error.localizedDescription }
        }
    }

    /// Active managed employees grouped by department, optionally filtered by a name/email query.
    func employeesByDepartment(matching query: String) -> [(department: String, employees: [ManagedEmployee])] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let employees = selectedAccount?.managedEmployees ?? []
        let matches = needle.isEmpty ? employees : employees.filter {
            $0.displayName.lowercased().contains(needle) || $0.email.lowercased().contains(needle)
        }
        return Dictionary(grouping: matches, by: \.departmentName)
            .map { (department: $0.key, employees: $0.value) }
            .sorted { $0.department.localizedCaseInsensitiveCompare($1.department) == .orderedAscending }
    }

    func isMonitored(_ email: String) -> Bool {
        let target = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return selectedAccount?.monitoredEmails.contains { normalized($0.address) == target } ?? false
    }

    func setMonitored(_ email: String, _ isMonitored: Bool) {
        let target = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else {
            return
        }
        if isMonitored {
            guard !self.isMonitored(target) else {
                return
            }
            updateSelectedAccount { $0.monitoredEmails.append(MonitoredEmail(address: target)) }
        } else {
            let lowered = target.lowercased()
            updateSelectedAccount { $0.monitoredEmails.removeAll { normalized($0.address) == lowered } }
        }
    }

    /// Monitored emails that don't map to a managed employee — i.e. people added manually. Keeps the
    /// picker and the manual fallback from showing the same person twice.
    var customMonitoredEmails: [String] {
        let managed = Set((selectedAccount?.managedEmployees ?? []).map { $0.email.lowercased() })
        return normalizedMonitoredEmails
            .filter { !managed.contains($0.lowercased()) }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    private func normalized(_ address: String) -> String {
        address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func selectAccount(id: UUID) {
        guard accounts.contains(where: { $0.id == id }) else {
            return
        }
        selectedAccountID = id
    }

    /// Signs in to Kakitangan with the given credentials and only adds the account if login
    /// succeeds, so blank or broken accounts never enter the list and block saving. The managed
    /// employee list is fetched with the same token so people can be picked straight away.
    func addAccount(email: String, password: String) async throws {
        let accountEmail = normalized(email)
        guard accountEmail.contains("@") else {
            throw NotifierError.invalidAccountEmail
        }
        guard !password.isEmpty else {
            throw NotifierError.passwordNotConfigured
        }
        guard !accounts.contains(where: { normalized($0.accountEmail) == accountEmail }) else {
            throw NotifierError.duplicateAccount
        }

        var account = MonitoredAccount(accountEmail: accountEmail)
        try await signIn(&account, password: password)
        accounts.append(account)
        selectedAccountID = account.id
        statusMessage = "Signed in as \(accountEmail). Select people to monitor, then save."
    }

    /// Verifies a new password for the selected account by logging in with it. The password stays
    /// in memory and reaches Keychain on Save, like every other settings change.
    func changeSelectedAccountPassword(to password: String) async throws {
        guard let selected = selectedAccount else {
            return
        }
        guard !password.isEmpty else {
            throw NotifierError.passwordNotConfigured
        }
        var account = selected
        try await signIn(&account, password: password)
        updateAccount(id: selected.id, ifEmailIs: selected.normalizedAccountEmail) { $0 = account }
        statusMessage = "Password verified for \(selected.normalizedAccountEmail). Click Save to store it."
    }

    /// Logs in (throwing if the credentials are rejected), then stores the password and refreshes
    /// the managed-employee list on `account`. A failed employee fetch doesn't undo the login; the
    /// picker shows it with a Try again button.
    private func signIn(_ account: inout MonitoredAccount, password: String) async throws {
        let client = KakitanganAPIClient()
        let token = try await client.login(accountEmail: account.normalizedAccountEmail, password: password)
        account.password = password
        account.employeeLoadError = nil
        do {
            account.managedEmployees = Self.activeEmployees(from: try await client.fetchManagedEmployees(token: token))
            account.hasLoadedEmployees = true
        } catch {
            account.employeeLoadError = error.localizedDescription
        }
    }

    private static func activeEmployees(from employees: [ManagedEmployee]) -> [ManagedEmployee] {
        employees
            .filter { !$0.isTerminated }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    func removeSelectedAccount() {
        guard accounts.count > 1, let selectedAccountIndex else {
            statusMessage = "Keep at least one Kakitangan account."
            return
        }
        accounts.remove(at: selectedAccountIndex)
        selectedAccountID = accounts[min(selectedAccountIndex, accounts.count - 1)].id
        statusMessage = "Account removed."
    }

    func updateGoogleCalendarLookAheadDays(_ days: Int) {
        googleCalendar.meetingLookAheadDays = min(max(days, 0), 365)
    }

    func updateGoogleCalendarLiveRefreshInterval(_ seconds: Int) {
        googleCalendar.liveRefreshIntervalSeconds = min(max(seconds, 15), 3_600)
    }

    func addMeetingReminder(minutes: Int) {
        guard let reminder = try? MeetingReminderLeadTime(minutes: minutes),
              !googleCalendar.reminderLeadTimes.contains(where: { $0.minutes == reminder.minutes }) else {
            return
        }
        googleCalendar.reminderLeadTimes.append(reminder)
        googleCalendar.reminderLeadTimes.sort()
    }

    func removeMeetingReminder(id: UUID) {
        googleCalendar.reminderLeadTimes.removeAll { $0.id == id }
    }

    private func updateSelectedAccount(_ update: (inout MonitoredAccount) -> Void) {
        guard let selectedAccountIndex else {
            return
        }
        update(&accounts[selectedAccountIndex])
    }

    /// Applies an async result only if the account still has the email it was fetched for, so a
    /// slow response can't land on an account whose login was edited meanwhile.
    private func updateAccount(id: UUID, ifEmailIs email: String, _ update: (inout MonitoredAccount) -> Void) {
        guard let index = accounts.firstIndex(where: { $0.id == id }),
              accounts[index].normalizedAccountEmail == email else {
            return
        }
        update(&accounts[index])
    }

    func addNotificationTime() {
        let usedMinutes = Set(notificationTimes.map(\.minutesSinceMidnight))
        let startingMinute = (notificationTimes.sorted().last?.minutesSinceMidnight ?? 480) + 60
        let minuteOfDay = (0..<1_440)
            .map { (startingMinute + $0) % 1_440 }
            .first { !usedMinutes.contains($0) }
        guard let minuteOfDay,
              let notificationTime = try? NotificationTime(
                  hour: minuteOfDay / 60,
                  minute: minuteOfDay % 60,
              ) else {
            statusMessage = "Another notification time could not be added."
            return
        }
        notificationTimes.append(notificationTime)
        notificationTimes.sort()
    }

    func updateNotificationTime(id: UUID, to date: Date) {
        let calendar = Calendar.current
        let hour = calendar.component(.hour, from: date)
        let minute = calendar.component(.minute, from: date)
        guard let replacement = try? NotificationTime(id: id, hour: hour, minute: minute) else {
            return
        }
        guard !notificationTimes.contains(where: {
            $0.id != id && $0.minutesSinceMidnight == replacement.minutesSinceMidnight
        }) else {
            statusMessage = "Each notification time must be different."
            return
        }
        guard let index = notificationTimes.firstIndex(where: { $0.id == id }) else {
            return
        }
        notificationTimes[index] = replacement
        notificationTimes.sort()
    }

    func removeNotificationTime(id: UUID) {
        notificationTimes.removeAll { $0.id == id }
    }

    /// Read-only fetch for the dashboard listing. Loads the latest leave report without sending
    /// notifications, so opening or refreshing the dashboard never spams alerts.
    func refreshWatchList() async {
        guard !isRefreshing else {
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }

        do {
            let configuration = try makeConfiguration()
            let passwords = try passwords(for: configuration.accounts)
            latestReport = try await LeaveCheckService(
                configuration: configuration,
                password: passwords[configuration.accounts[0].accountEmail] ?? "",
            ).check(passwords: passwords)
            statusMessage = ""
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func checkNow() async {
        isChecking = true
        defer { isChecking = false }

        do {
            let configuration = try persistConfiguration(requiresPassword: true)
            let passwords = try passwords(for: configuration.accounts)
            let report = try await LeaveCheckService(
                configuration: configuration,
                password: passwords[configuration.accounts[0].accountEmail] ?? "",
            ).check(passwords: passwords)
            latestReport = report
            statusMessage = "Checked successfully: \(report.leaves.count) matching leave record(s)."
            // Deliver off the UI critical path: the 1s throttle between multiple alerts must not
            // hold the spinner or defer the status message. The background runner still awaits.
            Task { try? await NotificationService.shared.send(report: report) }
        } catch {
            showConfigurationError(error)
        }
    }

    func installWeekdaySchedule() {
        isInstallingSchedule = true
        defer { isInstallingSchedule = false }

        do {
            let configuration = try saveForBackgroundCheck()
            try LaunchAgentService.installWeekdaySchedule(
                times: configuration.notificationTimes,
                runAtLogin: configuration.runAtLogin,
            )
            isWeekdayScheduleInstalled = LaunchAgentService.isWeekdayScheduleInstalled
            needsScheduleRefresh = false
            statusMessage = "Automatic leave checks are enabled."
        } catch {
            showConfigurationError(error)
        }
    }

    func testNotification() async {
        do {
            try await NotificationService.shared.sendTest()
            statusMessage = "Test notification sent."
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func connectGoogleCalendar() async {
        guard !isConnectingGoogleCalendar else {
            return
        }
        guard googleCalendar.isConfigured else {
            statusMessage = NotifierError.googleCalendarNotConfigured.localizedDescription
            return
        }
        isConnectingGoogleCalendar = true
        defer { isConnectingGoogleCalendar = false }

        do {
            let service = GoogleCalendarService()
            let user = try await service.signIn(presenting: NSApp.oauthPresentationWindow)
            googleCalendar.clientID = GoogleCalendarConfiguration.bundleClientID
            googleCalendar.ownerEmail = service.ownerEmail(for: user)
            try persistGoogleCalendar()
            statusMessage = "Google Calendar connected for \(googleCalendar.ownerEmail)."
            await refreshCalendarEvents()
        } catch {
            statusMessage = googleCalendarStatusMessage(for: error)
        }
    }

    func refreshCalendarEvents() async {
        guard !isRefreshingCalendar else {
            return
        }
        guard googleCalendar.isConfigured else {
            calendarEvents = []
            return
        }
        isRefreshingCalendar = true
        defer { isRefreshingCalendar = false }

        do {
            let service = GoogleCalendarService()
            let user = try await service.restorePreviousSignIn()
            let ownerEmail = service.ownerEmail(for: user)
            if googleCalendar.clientID != GoogleCalendarConfiguration.bundleClientID || googleCalendar.ownerEmail != ownerEmail {
                googleCalendar.clientID = GoogleCalendarConfiguration.bundleClientID
                googleCalendar.ownerEmail = ownerEmail
                try persistGoogleCalendar()
            }
            let accessToken = try await service.accessToken(for: user)
            let events = try await service.fetchEvents(
                accessToken: accessToken,
                ownerEmail: ownerEmail,
                daysAhead: googleCalendar.meetingLookAheadDays,
            )
            await handleCalendarEventsUpdate(events)
            calendarLastRefreshDate = Date()
            statusMessage = ""
        } catch NotifierError.secretNotConfigured {
            calendarEvents = []
        } catch {
            statusMessage = googleCalendarStatusMessage(for: error)
        }
    }

    func startCalendarLiveWatch() async {
        while !Task.isCancelled {
            await refreshCalendarEvents()
            let seconds = max(googleCalendar.liveRefreshIntervalSeconds, 15)
            try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
        }
    }

    func respondToMeeting(_ event: GoogleCalendarEvent, with responseStatus: CalendarResponseStatus) async {
        guard !respondingEventIDs.contains(event.id) else {
            return
        }
        respondingEventIDs.insert(event.id)
        defer { respondingEventIDs.remove(event.id) }
        do {
            let service = GoogleCalendarService()
            let user = try await service.restorePreviousSignIn()
            let scopedUser = try await service.userWithCalendarEventsScope(user, presenting: NSApp.oauthPresentationWindow)
            let accessToken = try await service.accessToken(for: scopedUser)
            let updated = try await service.updateResponse(
                event: event,
                responseStatus: responseStatus,
                accessToken: accessToken,
            )
            if let index = calendarEvents.firstIndex(where: { $0.id == event.id }) {
                calendarEvents[index] = updated
            }
            statusMessage = "Response updated to \(responseStatus.title)."
        } catch {
            statusMessage = googleCalendarStatusMessage(for: error)
        }
    }

    func deleteMeeting(_ event: GoogleCalendarEvent) async {
        guard event.canDelete, !deletingEventIDs.contains(event.id) else {
            return
        }
        deletingEventIDs.insert(event.id)
        defer { deletingEventIDs.remove(event.id) }

        do {
            let service = GoogleCalendarService()
            let user = try await service.userWithCalendarEventsScope(
                service.restorePreviousSignIn(),
                presenting: NSApp.oauthPresentationWindow,
            )
            try await service.deleteEvent(event, accessToken: service.accessToken(for: user))
            await handleCalendarEventsUpdate(calendarEvents.filter { $0.id != event.id })
            statusMessage = "Deleted \"\(event.title)\"."
        } catch {
            statusMessage = googleCalendarStatusMessage(for: error)
        }
    }

    func handle(_ request: DashboardRequest) {
        switch request {
        case let .section(section):
            dashboardSection = section
        case let .settings(section):
            beginEditing(section: section)
        case .newMeeting:
            beginNewMeeting()
        }
    }

    func beginNewMeeting() {
        guard isGoogleCalendarConnected else {
            statusMessage = "Connect Google Calendar in Settings to create meetings."
            return
        }
        dashboardSection = .meetings
        isPresentingNewMeeting = true
    }

    /// Creates the meeting and refreshes the list. Returns `false` when the sheet should stay open.
    func createMeeting(_ draft: MeetingDraft) async -> Bool {
        guard !isCreatingMeeting else {
            return false
        }
        isCreatingMeeting = true
        defer { isCreatingMeeting = false }

        do {
            let service = GoogleCalendarService()
            let user = try await service.userWithCalendarEventsScope(
                service.restorePreviousSignIn(),
                presenting: NSApp.oauthPresentationWindow,
            )
            let created = try await service.createEvent(
                draft,
                ownerEmail: service.ownerEmail(for: user),
                accessToken: service.accessToken(for: user),
            )
            await refreshCalendarEvents()
            statusMessage = "Created \"\(created.title)\" for \(created.timeRangeText)."
            return true
        } catch {
            statusMessage = googleCalendarStatusMessage(for: error)
            return false
        }
    }

    /// Opens the editor only for meetings created by the connected account.
    func beginEditingMeeting(_ event: GoogleCalendarEvent) {
        guard event.canEdit else {
            return
        }
        editingMeeting = event
    }

    /// Updates an owned meeting and replaces its row with the server's canonical version.
    func updateMeeting(_ event: GoogleCalendarEvent, with draft: MeetingDraft) async -> Bool {
        guard event.canEdit, !updatingEventIDs.contains(event.id) else {
            return false
        }
        updatingEventIDs.insert(event.id)
        defer { updatingEventIDs.remove(event.id) }

        do {
            let service = GoogleCalendarService()
            let user = try await service.userWithCalendarEventsScope(
                service.restorePreviousSignIn(),
                presenting: NSApp.oauthPresentationWindow,
            )
            let updated = try await service.updateEvent(
                event,
                with: draft,
                accessToken: service.accessToken(for: user),
            )
            // A series edit changes every listed occurrence (and making a meeting repeat adds
            // new ones), so reload the expanded list instead of swapping one row.
            if draft.recurrence.repeats || !event.recurrence.isEmpty {
                await refreshCalendarEvents()
            } else if let index = calendarEvents.firstIndex(where: { $0.id == event.id }) {
                calendarEvents[index] = updated
            }
            statusMessage = "Updated \"\(updated.title)\"."
            return true
        } catch {
            statusMessage = googleCalendarStatusMessage(for: error)
            return false
        }
    }

    /// The parent event of a repeating meeting, which holds the series' rule. Edits are applied to
    /// it so they cover every occurrence.
    func meetingSeries(for occurrence: GoogleCalendarEvent) async throws -> GoogleCalendarEvent {
        guard let seriesID = occurrence.recurringEventID else {
            return occurrence
        }
        let service = GoogleCalendarService()
        let user = try await service.restorePreviousSignIn()
        return try await service.fetchEvent(
            id: seriesID,
            ownerEmail: occurrence.ownerEmail,
            accessToken: service.accessToken(for: user),
        )
    }

    /// Free/busy for every guest and room plus the calendar owner, keyed by lowercased email.
    func guestAvailability(for draft: MeetingDraft) async throws -> [String: GuestAvailability] {
        let service = GoogleCalendarService()
        let user = try await service.userWithFreeBusyScope(
            service.restorePreviousSignIn(),
            presenting: NSApp.oauthPresentationWindow,
        )
        var emails = draft.availabilityEmails
        let ownerEmail = service.ownerEmail(for: user)
        if ownerEmail.contains("@"), !draft.hasGuest(ownerEmail) {
            emails.insert(ownerEmail, at: 0)
        }
        return try await service.fetchAvailability(
            emails: emails,
            during: draft.occupiedInterval(),
            accessToken: service.accessToken(for: user),
        )
    }

    /// Active managed employees across every saved Kakitangan account, deduplicated by email.
    var allManagedEmployees: [ManagedEmployee] {
        var seen: Set<String> = []
        return accounts
            .flatMap(\.managedEmployees)
            .filter { seen.insert($0.id).inserted }
    }

    private func handleCalendarEventsUpdate(_ events: [GoogleCalendarEvent]) async {
        let cancelledEvents = events.filter(\.isCancelled)
        let newCancelledEvents = cancelledEvents.filter { event in
            let known = knownCalendarEventIDs.contains(event.id)
            return known && !alertedCancelledEventIDs.contains(event.id)
        }
        calendarEvents = events
        knownCalendarEventIDs.formUnion(events.map(\.id))
        lastCancelledMeetingCount = newCancelledEvents.count
        for event in newCancelledEvents {
            alertedCancelledEventIDs.insert(event.id)
            try? await NotificationService.shared.sendCancelledMeetingAlert(event: event)
        }
        try? await NotificationService.shared.scheduleMeetingReminders(
            events: events.filter { !$0.isCancelled },
            leadTimes: googleCalendar.reminderLeadTimes,
        )
    }

    func disconnectGoogleCalendar() {
        Task {
            do {
                try await GoogleCalendarService().disconnect()
                googleCalendar.clientID = GoogleCalendarConfiguration.bundleClientID
                googleCalendar.ownerEmail = ""
                calendarEvents = []
                calendarLastRefreshDate = nil
                try persistGoogleCalendar()
                statusMessage = "Google Calendar disconnected."
            } catch {
                GoogleCalendarService().signOut()
                googleCalendar.ownerEmail = ""
                calendarEvents = []
                calendarLastRefreshDate = nil
                statusMessage = googleCalendarStatusMessage(for: error)
            }
        }
    }

    private func googleCalendarStatusMessage(for error: Error) -> String {
        let message = error.localizedDescription
        let lowercasedMessage = message.lowercased()
        if lowercasedMessage.contains("client_secret") || lowercasedMessage.contains("invalid_request") {
            return "Google rejected this OAuth client because it requires a client secret. Re-download GoogleService-Info.plist from the Firebase console for this bundle ID and make sure the Info.plist URL scheme matches its REVERSED_CLIENT_ID."
        }
        return message
    }

    private static func monitoredEmails(from addresses: [String]) -> [MonitoredEmail] {
        addresses.map { MonitoredEmail(address: $0) }
    }

    private static func monitoredAccounts(from accounts: [NotifierAccountConfiguration]) -> [MonitoredAccount] {
        accounts.map {
            MonitoredAccount(
                id: $0.id,
                accountEmail: $0.accountEmail,
                monitoredEmails: monitoredEmails(from: $0.monitoredEmails),
                hasSavedPassword: KeychainStore().hasPassword(account: $0.accountEmail),
            )
        }
    }

    private func makeConfiguration() throws -> NotifierConfiguration {
        let accountConfigurations = try accounts.enumerated().map { index, account in
            do {
                return try NotifierAccountConfiguration(
                    id: account.id,
                    accountEmail: account.accountEmail,
                    monitoredEmails: normalizedMonitoredEmails(for: account).map { $0.lowercased() },
                )
            } catch {
                // Every account is validated, so say which one failed rather than a bare message.
                let email = account.accountEmail.trimmingCharacters(in: .whitespacesAndNewlines)
                throw NotifierError.invalidAccount(
                    id: account.id,
                    label: email.isEmpty ? "Account \(index + 1)" : email,
                    reason: error.localizedDescription,
                )
            }
        }
        return try NotifierConfiguration(
            accounts: accountConfigurations,
            selectedAccountID: selectedAccountID,
            daysAhead: daysAhead,
            notificationTimes: notificationTimes,
            runAtLogin: runAtLogin,
            appVisibility: appVisibility,
            googleCalendar: googleCalendar,
        )
    }

    private func saveForBackgroundCheck() throws -> NotifierConfiguration {
        try persistConfiguration(requiresPassword: true)
    }

    private func persistConfiguration(requiresPassword: Bool) throws -> NotifierConfiguration {
        let configuration = try makeConfiguration()
        if requiresPassword {
            for account in accounts {
                let normalizedEmail = account.accountEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if account.password.isEmpty && !keychainStore.hasPassword(account: normalizedEmail) {
                    throw NotifierError.passwordNotConfigured
                }
            }
        }
        for account in accounts where !account.password.isEmpty {
            let normalizedEmail = account.accountEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            try keychainStore.save(password: account.password, account: normalizedEmail)
        }
        // Passwords now live in Keychain, so drop them from memory.
        accounts = accounts.map { account in
            var saved = account
            saved.hasSavedPassword = account.hasSavedPassword || !account.password.isEmpty
            saved.password = ""
            return saved
        }
        try configurationStore.save(configuration)
        return configuration
    }

    /// Saves only the Google Calendar section on top of the last saved setup, so connecting or
    /// disconnecting Calendar never commits (or is blocked by) unsaved account edits. Before the
    /// first setup is saved there is nothing to merge into; the in-memory value is saved with it.
    private func persistGoogleCalendar() throws {
        let saved = configurationStore.load()
        guard saved.isComplete else {
            return
        }
        try configurationStore.save(saved.replacingGoogleCalendar(googleCalendar))
    }

    private func loadSavedConfiguration() {
        let configuration = configurationStore.load()
        accounts = Self.monitoredAccounts(from: configuration.accounts)
        selectedAccountID = configuration.selectedAccountID ?? accounts.first?.id
        daysAhead = configuration.daysAhead
        notificationTimes = configuration.notificationTimes
        runAtLogin = configuration.runAtLogin
        appVisibility = configuration.appVisibility
        googleCalendar = configuration.googleCalendar
        googleCalendar.clientID = GoogleCalendarConfiguration.bundleClientID
        _ = applyAppVisibility()
    }

    private func passwords(for accounts: [NotifierAccountConfiguration]) throws -> [String: String] {
        try Dictionary(uniqueKeysWithValues: accounts.map { account in
            (account.accountEmail, try keychainStore.password(account: account.accountEmail))
        })
    }

    private func applyAppVisibility() -> Bool {
        applyEffectiveActivationPolicy(for: appVisibility)
    }

    private func notifyAppVisibilityChange() {
        NotificationCenter.default.post(
            name: .appVisibilityDidChange,
            object: nil,
            userInfo: ["appVisibility": appVisibility.rawValue],
        )
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        return formatter
    }()
}

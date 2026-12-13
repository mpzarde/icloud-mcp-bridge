import BridgeCore
import EventKit
import Foundation

/// All EventKit access goes through this actor so the single EKEventStore is
/// never used from two threads at once.
public actor EventKitStore {
    private let store = EKEventStore()

    public init() {}

    // MARK: - Permissions

    /// Asks for full access (shows the macOS prompt the first time). Returns whether it's granted.
    public func requestAccess(_ entity: EKEntityType) async -> Bool {
        if EKEventStore.authorizationStatus(for: entity) == .fullAccess { return true }
        do {
            return entity == .event
                ? try await store.requestFullAccessToEvents()
                : try await store.requestFullAccessToReminders()
        } catch {
            log("\(entity == .event ? "calendar" : "reminders") access error: \(error.localizedDescription)")
            return false
        }
    }

    /// Permission, plus whether an iCloud account shows up among the Mac's
    /// calendar sources. That's the "connected to iCloud" signal: EventKit sees
    /// iCloud only when the Mac is signed in and Calendars/Reminders sync is on.
    public func health(_ entity: EKEntityType) -> ModuleHealth {
        let what = entity == .event ? "Calendars" : "Reminders"
        let noun = entity == .event ? "calendars" : "lists"
        let status = EKEventStore.authorizationStatus(for: entity)
        let permission = Self.statusName(status)
        guard status == .fullAccess else {
            let fix = status == .notDetermined
                ? "Click Request Access to show the macOS prompt."
                : "Turn on iCloud MCP Bridge in System Settings > Privacy & Security > \(what)."
            return ModuleHealth(state: status == .notDetermined ? .warning : .error,
                                summary: "\(what) access: \(permission)", permission: permission,
                                canRequestAccess: status == .notDetermined, details: [fix])
        }
        store.refreshSourcesIfNecessary()
        let calendars = store.calendars(for: entity)
        var byAccount: [String: Int] = [:]
        for calendar in calendars { byAccount[Self.accountName(calendar), default: 0] += 1 }
        let iCloud = calendars.filter { Self.isICloud($0.source) }
        let singular = entity == .event ? "calendar" : "list"
        var details = byAccount.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value) \($0.value == 1 ? singular : noun)" }
        if iCloud.isEmpty {
            details.insert("No iCloud account found. Check System Settings > Apple Account > iCloud, and that \(what) sync is on.", at: 0)
            return ModuleHealth(state: .warning, summary: "Full access · no iCloud account", permission: permission,
                                iCloudConnected: false, details: details)
        }
        // Count everything the Mac syncs (Google, Exchange, subscriptions…), not just iCloud.
        let accounts = byAccount.count == 1 ? "1 account" : "\(byAccount.count) accounts"
        return ModuleHealth(state: .ok, summary: "Full access · \(calendars.count) \(noun) in \(accounts) · iCloud connected",
                            permission: permission, iCloudConnected: true, details: details)
    }

    /// The account a calendar belongs to, as people know it. macOS calls the
    /// source of the Contacts birthdays calendar "Other".
    static func accountName(_ calendar: EKCalendar) -> String {
        if calendar.type == .birthday { return "Contacts (birthdays)" }
        if let title = calendar.source?.title, !title.isEmpty { return title }
        return calendar.type == .local ? "On My Mac" : "Other"
    }

    private static func isICloud(_ source: EKSource?) -> Bool {
        guard let source, source.sourceType == .calDAV else { return false }
        return source.title.localizedCaseInsensitiveContains("icloud")
    }

    private static func statusName(_ status: EKAuthorizationStatus) -> String {
        switch status {
        case .fullAccess: return "full access"
        case .writeOnly: return "write-only (full access needed)"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "not determined"
        @unknown default: return "unknown"
        }
    }

    private func ensure(_ entity: EKEntityType) throws {
        let status = EKEventStore.authorizationStatus(for: entity)
        guard status == .fullAccess else {
            let what = entity == .event ? "Calendars" : "Reminders"
            throw ToolError("\(what) access is \(Self.statusName(status)). On the Mac, open iCloud MCP Bridge > Modules to grant it, or turn it on in System Settings > Privacy & Security > \(what).")
        }
        store.refreshSourcesIfNecessary()
    }

    // MARK: - Calendars and lists

    public func listCalendars(_ entity: EKEntityType) throws -> [String: Any] {
        try ensure(entity)
        let defaultID = entity == .event
            ? store.defaultCalendarForNewEvents?.calendarIdentifier
            : store.defaultCalendarForNewReminders()?.calendarIdentifier
        let calendars = store.calendars(for: entity)
            .sorted { ($0.source?.title ?? "", $0.title) < ($1.source?.title ?? "", $1.title) }
            .map { Self.calendarDict($0, defaultID: defaultID) }
        return [entity == .event ? "calendars" : "lists": calendars]
    }

    private static func calendarDict(_ calendar: EKCalendar, defaultID: String?) -> [String: Any] {
        [
            "id": calendar.calendarIdentifier,
            "title": calendar.title,
            "color": hexColor(calendar.cgColor),
            "account": accountName(calendar),
            "type": typeName(calendar.type),
            "writable": calendar.allowsContentModifications,
            "is_default": calendar.calendarIdentifier == defaultID,
        ]
    }

    private static func typeName(_ type: EKCalendarType) -> String {
        switch type {
        case .local: return "local"
        case .calDAV: return "caldav"
        case .exchange: return "exchange"
        case .subscription: return "subscription"
        case .birthday: return "birthday"
        @unknown default: return "other"
        }
    }

    /// Resolves calendar/list references (ids, or exact titles) to calendars. nil means "all".
    private func calendars(matching refs: [String]?, for entity: EKEntityType) throws -> [EKCalendar]? {
        guard let refs, !refs.isEmpty else { return nil }
        let all = store.calendars(for: entity)
        let kind = entity == .event ? "calendar" : "reminder list"
        let listTool = entity == .event ? "list_calendars" : "list_reminder_lists"
        return try refs.map { (ref: String) throws -> EKCalendar in
            if let exact = all.first(where: { $0.calendarIdentifier == ref }) { return exact }
            let byName = all.filter { $0.title.caseInsensitiveCompare(ref) == .orderedSame }
            if byName.count == 1 { return byName[0] }
            if byName.count > 1 {
                throw ToolError("'\(ref)' matches \(byName.count) \(kind)s by name; pass the id from \(listTool) instead.")
            }
            throw ToolError("No \(kind) named or with id '\(ref)'. Use \(listTool) to see what exists.")
        }
    }

    private func writableCalendar(_ ref: String?, for entity: EKEntityType) throws -> EKCalendar {
        let calendar: EKCalendar?
        if let ref = nonEmpty(ref) {
            calendar = try calendars(matching: [ref], for: entity)?.first
        } else {
            calendar = entity == .event ? store.defaultCalendarForNewEvents : store.defaultCalendarForNewReminders()
        }
        guard let calendar else {
            throw ToolError("No default \(entity == .event ? "calendar" : "reminder list") is set; pass one explicitly.")
        }
        guard calendar.allowsContentModifications else {
            throw ToolError("'\(calendar.title)' is read-only.")
        }
        return calendar
    }

    // MARK: - Reminder list maintenance

    public func createReminderList(_ args: Args) throws -> [String: Any] {
        try ensure(.reminder)
        let title = try args.requiredString("title").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw ToolError("title can't be empty.") }
        let source = try reminderSource(args.string("account"))
        let list = EKCalendar(for: .reminder, eventStore: store)
        list.title = title
        list.source = source
        if let color = args.string("color") { list.cgColor = try Self.parseColor(color) }
        try store.saveCalendar(list, commit: true)
        return ["created": true, "list": Self.calendarDict(list, defaultID: store.defaultCalendarForNewReminders()?.calendarIdentifier)]
    }

    public func updateReminderList(_ args: Args) throws -> [String: Any] {
        try ensure(.reminder)
        let list = try editableList(try args.requiredString("list"))
        var changed = false
        if let title = args.string("title") {
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw ToolError("title can't be empty.") }
            list.title = trimmed
            changed = true
        }
        if let color = args.string("color") {
            list.cgColor = try Self.parseColor(color)
            changed = true
        }
        guard changed else { throw ToolError("Pass title and/or color to change.") }
        try store.saveCalendar(list, commit: true)
        return ["updated": true, "list": Self.calendarDict(list, defaultID: store.defaultCalendarForNewReminders()?.calendarIdentifier)]
    }

    /// Deleting a list deletes its reminders too, so a non-empty list needs the
    /// caller to confirm how many reminders will go.
    public func deleteReminderList(_ args: Args) async throws -> [String: Any] {
        try ensure(.reminder)
        let list = try editableList(try args.requiredString("list"))
        if list.calendarIdentifier == store.defaultCalendarForNewReminders()?.calendarIdentifier {
            throw ToolError("'\(list.title)' is the default list for new reminders. Choose another default in the Reminders app first.")
        }
        let reminders = await fetchReminders(store.predicateForReminders(in: [list]))
        let open = reminders.filter { !$0.isCompleted }.count
        if !reminders.isEmpty {
            let confirmed = args.int("confirm_reminder_count")
            guard confirmed == reminders.count else {
                throw ToolError("'\(list.title)' contains \(reminders.count) reminder\(reminders.count == 1 ? "" : "s") (\(open) not completed), which would be deleted with it. Confirm with the user, then call again with confirm_reminder_count: \(reminders.count). Or move them to another list first with update_reminder.")
            }
        }
        let summary = Self.calendarDict(list, defaultID: nil)
        try store.removeCalendar(list, commit: true)
        return ["deleted": true, "list": summary, "reminders_deleted": reminders.count]
    }

    private func editableList(_ ref: String) throws -> EKCalendar {
        guard let list = try calendars(matching: [ref], for: .reminder)?.first else {
            throw ToolError("No reminder list '\(ref)'.")
        }
        guard list.allowsContentModifications, !list.isImmutable else {
            throw ToolError("'\(list.title)' can't be changed (it's read-only or managed by its account).")
        }
        return list
    }

    /// The account for a new list: the one named, else the default list's account (normally iCloud).
    private func reminderSource(_ account: String?) throws -> EKSource {
        let candidates = store.sources.filter { !$0.calendars(for: .reminder).isEmpty || $0.sourceType == .calDAV || $0.sourceType == .local }
        if let account = nonEmpty(account) {
            let matches = candidates.filter { $0.title.caseInsensitiveCompare(account) == .orderedSame || $0.sourceIdentifier == account }
            guard let match = matches.first else {
                let names = Set(store.calendars(for: .reminder).compactMap { $0.source?.title }).sorted()
                throw ToolError("No account named '\(account)'. Accounts with reminder lists: \(names.joined(separator: ", ")).")
            }
            return match
        }
        if let source = store.defaultCalendarForNewReminders()?.source { return source }
        if let icloud = candidates.first(where: { Self.isICloud($0) }) { return icloud }
        throw ToolError("No account to create the list in; pass account (see list_reminder_lists).")
    }

    private static func hexColor(_ color: CGColor?) -> String {
        guard let color, let rgb = color.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil),
              let c = rgb.components, c.count >= 3 else { return "" }
        return String(format: "#%02X%02X%02X", Int(round(c[0] * 255)), Int(round(c[1] * 255)), Int(round(c[2] * 255)))
    }

    private static let namedColors: [String: String] = [
        "red": "#FF3B30", "orange": "#FF9500", "yellow": "#FFCC00", "green": "#34C759", "blue": "#007AFF",
        "purple": "#AF52DE", "brown": "#A2845E", "pink": "#FF2D55", "teal": "#5AC8FA", "gray": "#8E8E93", "grey": "#8E8E93",
    ]

    private static func parseColor(_ text: String) throws -> CGColor {
        var hex = text.trimmingCharacters(in: .whitespaces).lowercased()
        if let named = namedColors[hex] { hex = named.lowercased() }
        if hex.hasPrefix("#") { hex.removeFirst() }
        guard hex.count == 6, let value = UInt32(hex, radix: 16) else {
            throw ToolError("color must be #RRGGBB or one of: \(namedColors.keys.filter { $0 != "grey" }.sorted().joined(separator: ", ")).")
        }
        return CGColor(srgbRed: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
                       blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }

    // MARK: - Events

    public func listEvents(_ args: Args) throws -> [String: Any] {
        try ensure(.event)
        guard let start = try DateUtil.rangeStart(args.string("start"), field: "start") else {
            throw ToolError("'start' is required")
        }
        guard let end = try DateUtil.rangeEnd(args.string("end"), field: "end") else {
            throw ToolError("'end' is required")
        }
        guard end > start else { throw ToolError("'end' must be after 'start'") }
        guard end.timeIntervalSince(start) <= 4 * 366 * 86400 else {
            throw ToolError("The range can be at most 4 years.")
        }
        let selected = try calendars(matching: args.stringArray("calendars"), for: .event)
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: selected)
        var events = store.events(matching: predicate).sorted { $0.startDate < $1.startDate }
        if let query = nonEmpty(args.string("query"))?.lowercased() {
            events = events.filter { event in
                [event.title, event.location, event.notes].contains { ($0 ?? "").lowercased().contains(query) }
            }
        }
        let limit = min(max(args.int("limit") ?? 200, 1), 2000)
        return [
            "count": events.count,
            "truncated": events.count > limit,
            "events": events.prefix(limit).map(Self.eventDict),
        ]
    }

    public func createEvent(_ args: Args) throws -> [String: Any] {
        try ensure(.event)
        let title = try args.requiredString("title")
        let start = try DateUtil.parse(try args.requiredString("start"), field: "start")
        let allDay = args.bool("all_day") ?? start.dateOnly
        let end: Date
        if let endText = nonEmpty(args.string("end")) {
            end = try DateUtil.parse(endText, field: "end").date
        } else {
            end = allDay ? start.date : start.date.addingTimeInterval(3600)
        }
        guard end >= start.date else { throw ToolError("'end' is before 'start'") }

        let event = EKEvent(eventStore: store)
        event.calendar = try writableCalendar(args.string("calendar"), for: .event)
        event.title = title
        event.isAllDay = allDay
        event.startDate = start.date
        event.endDate = end
        try applyCommonFields(args, to: event)
        if let rule = try recurrenceRule(args.raw["recurrence"]) { event.recurrenceRules = [rule] }
        try store.save(event, span: .thisEvent, commit: true)
        return ["created": true, "event": Self.eventDict(event)]
    }

    public func updateEvent(_ args: Args) throws -> [String: Any] {
        try ensure(.event)
        let event = try findEvent(args)
        let span = try spanArg(args)

        if let title = args.string("title") { event.title = title }
        if let ref = nonEmpty(args.string("calendar")) {
            event.calendar = try writableCalendar(ref, for: .event)
        }

        let duration = event.endDate.timeIntervalSince(event.startDate)
        let newStart = try nonEmpty(args.string("start")).map { try DateUtil.parse($0, field: "start") }
        if let allDay = args.bool("all_day") {
            event.isAllDay = allDay
        } else if let newStart, newStart.dateOnly {
            event.isAllDay = true
        }
        if let newStart { event.startDate = newStart.date }
        if let endText = nonEmpty(args.string("end")) {
            event.endDate = try DateUtil.parse(endText, field: "end").date
        } else if let newStart {
            event.endDate = newStart.date.addingTimeInterval(duration)
        }
        guard event.endDate >= event.startDate else { throw ToolError("'end' is before 'start'") }

        try applyCommonFields(args, to: event)
        if args.has("recurrence") {
            if let rule = try recurrenceRule(args.raw["recurrence"]) {
                event.recurrenceRules = [rule]
            } else {
                event.recurrenceRules = nil
            }
        }
        try store.save(event, span: span, commit: true)
        return ["updated": true, "event": Self.eventDict(event)]
    }

    public func deleteEvent(_ args: Args) throws -> [String: Any] {
        try ensure(.event)
        let event = try findEvent(args)
        let span = try spanArg(args)
        let summary = Self.eventDict(event)
        try store.remove(event, span: span, commit: true)
        return ["deleted": true, "event": summary]
    }

    private func findEvent(_ args: Args) throws -> EKEvent {
        let id = try args.requiredString("event_id")
        guard let base = store.event(withIdentifier: id) else {
            throw ToolError("No event with id '\(id)'.")
        }
        guard let occurrence = nonEmpty(args.string("occurrence_start")) else { return base }
        let target = try DateUtil.parse(occurrence, field: "occurrence_start").date
        let predicate = store.predicateForEvents(
            withStart: target.addingTimeInterval(-2 * 86400),
            end: target.addingTimeInterval(2 * 86400),
            calendars: [base.calendar]
        )
        let match = store.events(matching: predicate).first { candidate in
            guard candidate.eventIdentifier == id else { return false }
            let startMatches = abs(candidate.startDate.timeIntervalSince(target)) < 1
            let occurrenceMatches = abs((candidate.occurrenceDate ?? .distantPast).timeIntervalSince(target)) < 1
            return startMatches || occurrenceMatches
        }
        guard let match else {
            throw ToolError("Event '\(id)' has no occurrence starting at \(occurrence).")
        }
        return match
    }

    private func spanArg(_ args: Args) throws -> EKSpan {
        switch (args.string("span") ?? "this").lowercased() {
        case "this": return .thisEvent
        case "future": return .futureEvents
        default: throw ToolError("'span' must be 'this' or 'future'")
        }
    }

    private static func eventDict(_ event: EKEvent) -> [String: Any] {
        let attendees = (event.attendees ?? []).map { $0.name ?? $0.url.absoluteString }
        let alarms = (event.alarms ?? []).compactMap { alarm -> Int? in
            alarm.absoluteDate == nil ? Int(-alarm.relativeOffset / 60) : nil
        }
        let fields: [String: Any?] = [
            "id": event.eventIdentifier,
            "calendar_id": event.calendar?.calendarIdentifier,
            "calendar": event.calendar?.title,
            "title": event.title,
            "start": event.isAllDay ? DateUtil.dateOnly(event.startDate) : DateUtil.iso(event.startDate),
            "end": event.isAllDay ? DateUtil.dateOnly(event.endDate) : DateUtil.iso(event.endDate),
            "all_day": event.isAllDay,
            "recurring": event.hasRecurrenceRules,
            "occurrence_start": event.hasRecurrenceRules ? DateUtil.iso(event.startDate) : nil,
            "location": nonEmpty(event.location),
            "notes": nonEmpty(event.notes),
            "url": event.url?.absoluteString,
            "organizer": event.organizer?.name,
            "attendees": attendees.isEmpty ? nil : attendees,
            "alarms_minutes_before": alarms.isEmpty ? nil : alarms,
        ]
        return fields.compactMapValues { $0 }
    }

    // MARK: - Reminders

    public func listReminders(_ args: Args) async throws -> [String: Any] {
        try ensure(.reminder)
        let lists = try calendars(matching: args.stringArray("lists"), for: .reminder)
        let status = (args.string("status") ?? "incomplete").lowercased()
        let dueAfter = try DateUtil.rangeStart(args.string("due_after"), field: "due_after")
        let dueBefore = try DateUtil.rangeEnd(args.string("due_before"), field: "due_before")

        let predicate: NSPredicate
        switch status {
        case "incomplete":
            predicate = store.predicateForIncompleteReminders(withDueDateStarting: dueAfter, ending: dueBefore, calendars: lists)
        case "completed":
            let completedAfter = try DateUtil.rangeStart(args.string("completed_after"), field: "completed_after")
            let completedBefore = try DateUtil.rangeEnd(args.string("completed_before"), field: "completed_before")
            predicate = store.predicateForCompletedReminders(withCompletionDateStarting: completedAfter, ending: completedBefore, calendars: lists)
        case "all":
            predicate = store.predicateForReminders(in: lists)
        default:
            throw ToolError("'status' must be 'incomplete', 'completed' or 'all'")
        }

        var reminders = await fetchReminders(predicate)
        if status != "incomplete", dueAfter != nil || dueBefore != nil {
            reminders = reminders.filter { reminder in
                guard let due = Self.dueDate(reminder) else { return false }
                return (dueAfter.map { due >= $0 } ?? true) && (dueBefore.map { due <= $0 } ?? true)
            }
        }
        if let query = nonEmpty(args.string("query"))?.lowercased() {
            reminders = reminders.filter { reminder in
                [reminder.title, reminder.notes].contains { ($0 ?? "").lowercased().contains(query) }
            }
        }
        if status == "completed" {
            reminders.sort { ($0.completionDate ?? .distantPast) > ($1.completionDate ?? .distantPast) }
        } else {
            reminders.sort(by: Self.dueOrder)
        }
        let limit = min(max(args.int("limit") ?? 200, 1), 2000)
        return [
            "count": reminders.count,
            "truncated": reminders.count > limit,
            "reminders": reminders.prefix(limit).map(Self.reminderDict),
        ]
    }

    public func createReminder(_ args: Args) throws -> [String: Any] {
        try ensure(.reminder)
        let reminder = EKReminder(eventStore: store)
        reminder.title = try args.requiredString("title")
        reminder.calendar = try writableCalendar(args.string("list"), for: .reminder)
        try applyCommonFields(args, to: reminder)
        if args.has("priority") { reminder.priority = try Self.parsePriority(args.raw["priority"]) }
        if let due = nonEmpty(args.string("due")) {
            try setDue(reminder, due, alarm: args.bool("alarm") ?? true)
        }
        if let rule = try recurrenceRule(args.raw["recurrence"]) {
            guard reminder.dueDateComponents != nil else { throw ToolError("A repeating reminder needs a 'due' date.") }
            reminder.recurrenceRules = [rule]
        }
        try store.save(reminder, commit: true)
        return ["created": true, "reminder": Self.reminderDict(reminder)]
    }

    public func updateReminder(_ args: Args) throws -> [String: Any] {
        try ensure(.reminder)
        let reminder = try findReminder(args)
        if let title = args.string("title") { reminder.title = title }
        if let ref = nonEmpty(args.string("list")) {
            reminder.calendar = try writableCalendar(ref, for: .reminder)
        }
        try applyCommonFields(args, to: reminder)
        if args.has("priority") { reminder.priority = try Self.parsePriority(args.raw["priority"]) }
        if args.has("due") { try setDue(reminder, args.string("due"), alarm: args.bool("alarm") ?? true) }
        if args.has("recurrence") {
            if let rule = try recurrenceRule(args.raw["recurrence"]) {
                guard reminder.dueDateComponents != nil else { throw ToolError("A repeating reminder needs a 'due' date.") }
                reminder.recurrenceRules = [rule]
            } else {
                reminder.recurrenceRules = nil
            }
        }
        if let completed = args.bool("completed") { reminder.isCompleted = completed }
        try store.save(reminder, commit: true)
        return ["updated": true, "reminder": Self.reminderDict(reminder)]
    }

    public func deleteReminder(_ args: Args) throws -> [String: Any] {
        try ensure(.reminder)
        let reminder = try findReminder(args)
        let summary = Self.reminderDict(reminder)
        try store.remove(reminder, commit: true)
        return ["deleted": true, "reminder": summary]
    }

    private func fetchReminders(_ predicate: NSPredicate) async -> [EKReminder] {
        await withCheckedContinuation { continuation in
            store.fetchReminders(matching: predicate) { reminders in
                continuation.resume(returning: reminders ?? [])
            }
        }
    }

    private func findReminder(_ args: Args) throws -> EKReminder {
        let id = try args.requiredString("reminder_id")
        guard let reminder = store.calendarItem(withIdentifier: id) as? EKReminder else {
            throw ToolError("No reminder with id '\(id)'.")
        }
        return reminder
    }

    /// Sets (or with nil/empty, clears) the due date. A due time also gets an
    /// alarm, so the reminder notifies like one made in the Reminders app.
    private func setDue(_ reminder: EKReminder, _ text: String?, alarm: Bool) throws {
        for existing in (reminder.alarms ?? []) where existing.absoluteDate != nil {
            reminder.removeAlarm(existing)
        }
        guard let text = nonEmpty(text) else {
            reminder.dueDateComponents = nil
            return
        }
        let parsed = try DateUtil.parse(text, field: "due")
        let components: Set<Calendar.Component> = parsed.dateOnly
            ? [.year, .month, .day]
            : [.year, .month, .day, .hour, .minute]
        reminder.dueDateComponents = Calendar.current.dateComponents(components, from: parsed.date)
        if alarm && !parsed.dateOnly {
            reminder.addAlarm(EKAlarm(absoluteDate: parsed.date))
        }
    }

    private static func dueDate(_ reminder: EKReminder) -> Date? {
        guard let components = reminder.dueDateComponents else { return nil }
        return (components.calendar ?? Calendar.current).date(from: components)
    }

    private static func dueString(_ components: DateComponents?) -> String? {
        guard let components, let year = components.year, let month = components.month, let day = components.day else {
            return nil
        }
        if components.hour == nil {
            return String(format: "%04d-%02d-%02d", year, month, day)
        }
        guard let date = (components.calendar ?? Calendar.current).date(from: components) else { return nil }
        return DateUtil.iso(date)
    }

    private static func dueOrder(_ a: EKReminder, _ b: EKReminder) -> Bool {
        switch (dueDate(a), dueDate(b)) {
        case let (x?, y?):
            if x != y { return x < y }
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        default:
            break
        }
        return (a.creationDate ?? .distantPast) < (b.creationDate ?? .distantPast)
    }

    private static func priorityName(_ priority: Int) -> String {
        switch priority {
        case 1...4: return "high"
        case 5: return "medium"
        case 6...9: return "low"
        default: return "none"
        }
    }

    private static func parsePriority(_ value: Any?) throws -> Int {
        if value == nil || value is NSNull { return 0 }
        if let number = value as? NSNumber, (0...9).contains(number.intValue) { return number.intValue }
        switch (value as? String ?? "").lowercased() {
        case "none", "": return 0
        case "high": return 1
        case "medium": return 5
        case "low": return 9
        default: throw ToolError("'priority' must be none, low, medium or high")
        }
    }

    private static func reminderDict(_ reminder: EKReminder) -> [String: Any] {
        let fields: [String: Any?] = [
            "id": reminder.calendarItemIdentifier,
            "list_id": reminder.calendar?.calendarIdentifier,
            "list": reminder.calendar?.title,
            "title": reminder.title,
            "notes": nonEmpty(reminder.notes),
            "due": dueString(reminder.dueDateComponents),
            "completed": reminder.isCompleted,
            "completed_at": reminder.completionDate.map(DateUtil.iso),
            "priority": priorityName(reminder.priority),
            "url": reminder.url?.absoluteString,
            "recurring": reminder.hasRecurrenceRules,
            "created_at": reminder.creationDate.map(DateUtil.iso),
            "modified_at": reminder.lastModifiedDate.map(DateUtil.iso),
        ]
        return fields.compactMapValues { $0 }
    }

    // MARK: - Shared helpers

    /// notes, url, and for events location and alarms. Empty string clears a field.
    private func applyCommonFields(_ args: Args, to item: EKCalendarItem) throws {
        if args.has("notes") { item.notes = nonEmpty(args.string("notes")) }
        if args.has("url") {
            if let text = nonEmpty(args.string("url")) {
                guard let url = URL(string: text) else { throw ToolError("'url' is not a valid URL") }
                item.url = url
            } else {
                item.url = nil
            }
        }
        if let event = item as? EKEvent {
            if args.has("location") { event.location = nonEmpty(args.string("location")) }
            if args.has("alarms_minutes_before") {
                let alarms = (args.intArray("alarms_minutes_before") ?? []).map { minutes in
                    EKAlarm(relativeOffset: TimeInterval(-minutes * 60))
                }
                event.alarms = alarms.isEmpty ? nil : alarms
            }
        }
    }

    private func recurrenceRule(_ value: Any?) throws -> EKRecurrenceRule? {
        if value == nil || value is NSNull { return nil }
        guard let object = value as? [String: Any] else { throw ToolError("'recurrence' must be an object") }
        let args = Args(object)
        let frequency: EKRecurrenceFrequency
        switch (args.string("frequency") ?? "").lowercased() {
        case "daily": frequency = .daily
        case "weekly": frequency = .weekly
        case "monthly": frequency = .monthly
        case "yearly": frequency = .yearly
        default: throw ToolError("'recurrence.frequency' must be daily, weekly, monthly or yearly")
        }
        let interval = max(1, args.int("interval") ?? 1)
        var end: EKRecurrenceEnd?
        if let count = args.int("count"), count > 0 {
            end = EKRecurrenceEnd(occurrenceCount: count)
        } else if let until = try DateUtil.rangeEnd(args.string("until"), field: "recurrence.until") {
            end = EKRecurrenceEnd(end: until)
        }
        return EKRecurrenceRule(recurrenceWith: frequency, interval: interval, end: end)
    }
}

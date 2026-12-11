import Foundation

final class ToolRegistry {
    let definitions: [[String: Any]]
    private let names: Set<String>
    private let store: EventKitStore

    init(store: EventKitStore) {
        self.store = store
        let parsed = (try? JSONSerialization.jsonObject(with: Data(toolDefinitionsJSON.utf8))) as? [[String: Any]]
        guard let parsed, !parsed.isEmpty else { fatalError("tool definitions JSON failed to parse") }
        definitions = parsed
        names = Set(parsed.compactMap { $0["name"] as? String })
    }

    func has(_ name: String) -> Bool { names.contains(name) }

    func call(_ name: String, _ args: Args) async throws -> [String: Any] {
        switch name {
        case "get_current_time": return Self.currentTime()
        case "list_calendars": return try await store.listCalendars(.event)
        case "list_events": return try await store.listEvents(args)
        case "create_event": return try await store.createEvent(args)
        case "update_event": return try await store.updateEvent(args)
        case "delete_event": return try await store.deleteEvent(args)
        case "list_reminder_lists": return try await store.listCalendars(.reminder)
        case "list_reminders": return try await store.listReminders(args)
        case "create_reminder": return try await store.createReminder(args)
        case "update_reminder": return try await store.updateReminder(args)
        case "delete_reminder": return try await store.deleteReminder(args)
        default: throw ToolError("Unknown tool: \(name)")
        }
    }

    private static func currentTime() -> [String: Any] {
        let now = Date()
        let zone = TimeZone.current
        let weekday = DateFormatter()
        weekday.locale = Locale(identifier: "en_US_POSIX")
        weekday.dateFormat = "EEEE"
        return [
            "now": DateUtil.iso(now),
            "date": DateUtil.dateOnly(now),
            "weekday": weekday.string(from: now),
            "timezone": zone.identifier,
            "utc_offset_minutes": zone.secondsFromGMT(for: now) / 60,
        ]
    }
}

// Kept as JSON so the schemas read like the MCP spec and avoid giant Swift literals.
private let toolDefinitionsJSON = #"""
[
  {
    "name": "get_current_time",
    "description": "Current date, time, weekday and time zone of the Mac that holds the calendars. Call this before interpreting relative dates like 'tomorrow' or 'next Friday'.",
    "inputSchema": {"type": "object", "properties": {}},
    "annotations": {"title": "Current time", "readOnlyHint": true, "openWorldHint": false}
  },
  {
    "name": "list_calendars",
    "description": "List all event calendars (iCloud, Google, Exchange, subscribed...) with their ids, account, whether they are writable and which is the default for new events.",
    "inputSchema": {"type": "object", "properties": {}},
    "annotations": {"title": "List calendars", "readOnlyHint": true, "openWorldHint": false}
  },
  {
    "name": "list_events",
    "description": "List calendar events that overlap a time range, sorted by start. Recurring events are expanded into individual occurrences; each has an occurrence_start that identifies it for update_event/delete_event. Dates: ISO 8601 with offset, local 'YYYY-MM-DDTHH:MM' (Mac time zone), or 'YYYY-MM-DD' (a bare end date includes that whole day).",
    "inputSchema": {
      "type": "object",
      "properties": {
        "start": {"type": "string", "description": "Range start, e.g. 2026-12-11 or 2026-12-11T09:00"},
        "end": {"type": "string", "description": "Range end, e.g. 2026-12-18. At most 4 years after start."},
        "calendars": {"type": "array", "items": {"type": "string"}, "description": "Calendar ids or exact names to include. Omit for all calendars."},
        "query": {"type": "string", "description": "Case-insensitive text to match in title, location or notes."},
        "limit": {"type": "integer", "description": "Max events to return (default 200, max 2000)."}
      },
      "required": ["start", "end"]
    },
    "annotations": {"title": "List events", "readOnlyHint": true, "openWorldHint": false}
  },
  {
    "name": "create_event",
    "description": "Create a calendar event. A date-only start (YYYY-MM-DD) makes an all-day event. Without end, timed events last 1 hour and all-day events 1 day. For all-day events, end is the last day (inclusive).",
    "inputSchema": {
      "type": "object",
      "properties": {
        "title": {"type": "string"},
        "start": {"type": "string", "description": "e.g. 2026-12-11T14:00 (Mac local time), 2026-12-11T14:00:00-05:00, or 2026-12-11 for all-day"},
        "end": {"type": "string"},
        "all_day": {"type": "boolean"},
        "calendar": {"type": "string", "description": "Calendar id or exact name. Omit for the default calendar."},
        "location": {"type": "string"},
        "notes": {"type": "string"},
        "url": {"type": "string"},
        "alarms_minutes_before": {"type": "array", "items": {"type": "integer"}, "description": "Alerts, in minutes before start, e.g. [10, 60]."},
        "recurrence": {
          "type": "object",
          "description": "Repeat rule. Give count or until (or neither, to repeat forever).",
          "properties": {
            "frequency": {"type": "string", "enum": ["daily", "weekly", "monthly", "yearly"]},
            "interval": {"type": "integer", "description": "Every N periods (default 1)."},
            "count": {"type": "integer", "description": "Total number of occurrences."},
            "until": {"type": "string", "description": "Last date to repeat on."}
          },
          "required": ["frequency"]
        }
      },
      "required": ["title", "start"]
    },
    "annotations": {"title": "Create event", "readOnlyHint": false, "destructiveHint": false, "openWorldHint": false}
  },
  {
    "name": "update_event",
    "description": "Change an existing event. Only the fields you pass change; pass an empty string to clear location, notes or url. Changing start without end keeps the duration. For a recurring event, pass occurrence_start (from list_events) and span: 'this' changes only that occurrence, 'future' changes it and all later ones.",
    "inputSchema": {
      "type": "object",
      "properties": {
        "event_id": {"type": "string"},
        "occurrence_start": {"type": "string", "description": "For recurring events: the occurrence_start value from list_events."},
        "span": {"type": "string", "enum": ["this", "future"], "description": "Default 'this'."},
        "title": {"type": "string"},
        "start": {"type": "string"},
        "end": {"type": "string"},
        "all_day": {"type": "boolean"},
        "calendar": {"type": "string", "description": "Move to this calendar (id or exact name)."},
        "location": {"type": "string"},
        "notes": {"type": "string"},
        "url": {"type": "string"},
        "alarms_minutes_before": {"type": "array", "items": {"type": "integer"}, "description": "Replaces all alerts; [] removes them."},
        "recurrence": {
          "type": ["object", "null"],
          "description": "New repeat rule ({frequency, interval, count, until}), or null to stop repeating.",
          "properties": {
            "frequency": {"type": "string", "enum": ["daily", "weekly", "monthly", "yearly"]},
            "interval": {"type": "integer"},
            "count": {"type": "integer"},
            "until": {"type": "string"}
          }
        }
      },
      "required": ["event_id"]
    },
    "annotations": {"title": "Update event", "readOnlyHint": false, "destructiveHint": true, "idempotentHint": true, "openWorldHint": false}
  },
  {
    "name": "delete_event",
    "description": "Delete an event. For a recurring event pass occurrence_start and span ('this' = only that occurrence, 'future' = it and all later ones). Without occurrence_start, span 'future' on a recurring event deletes the whole series.",
    "inputSchema": {
      "type": "object",
      "properties": {
        "event_id": {"type": "string"},
        "occurrence_start": {"type": "string"},
        "span": {"type": "string", "enum": ["this", "future"], "description": "Default 'this'."}
      },
      "required": ["event_id"]
    },
    "annotations": {"title": "Delete event", "readOnlyHint": false, "destructiveHint": true, "idempotentHint": true, "openWorldHint": false}
  },
  {
    "name": "list_reminder_lists",
    "description": "List all Reminders lists with their ids, account, whether they are writable and which is the default for new reminders.",
    "inputSchema": {"type": "object", "properties": {}},
    "annotations": {"title": "List reminder lists", "readOnlyHint": true, "openWorldHint": false}
  },
  {
    "name": "list_reminders",
    "description": "List reminders. By default returns incomplete reminders from all lists, soonest due first (undated last). With due_after/due_before, only reminders with a due date in that range are returned. A bare due_before date includes that whole day.",
    "inputSchema": {
      "type": "object",
      "properties": {
        "lists": {"type": "array", "items": {"type": "string"}, "description": "List ids or exact names. Omit for all lists."},
        "status": {"type": "string", "enum": ["incomplete", "completed", "all"], "description": "Default 'incomplete'."},
        "due_after": {"type": "string"},
        "due_before": {"type": "string"},
        "completed_after": {"type": "string", "description": "Only with status 'completed'."},
        "completed_before": {"type": "string", "description": "Only with status 'completed'."},
        "query": {"type": "string", "description": "Case-insensitive text to match in title or notes."},
        "limit": {"type": "integer", "description": "Max reminders to return (default 200, max 2000)."}
      }
    },
    "annotations": {"title": "List reminders", "readOnlyHint": true, "openWorldHint": false}
  },
  {
    "name": "create_reminder",
    "description": "Create a reminder. due may be a date (YYYY-MM-DD) or a date and time; a due time also adds an alert at that time unless alarm is false.",
    "inputSchema": {
      "type": "object",
      "properties": {
        "title": {"type": "string"},
        "list": {"type": "string", "description": "List id or exact name. Omit for the default list."},
        "due": {"type": "string", "description": "e.g. 2026-12-12 or 2026-12-12T09:00"},
        "alarm": {"type": "boolean", "description": "Alert at the due time (default true; ignored for date-only due)."},
        "notes": {"type": "string"},
        "priority": {"type": "string", "enum": ["none", "low", "medium", "high"]},
        "url": {"type": "string"},
        "recurrence": {
          "type": "object",
          "description": "Repeat rule; needs a due date.",
          "properties": {
            "frequency": {"type": "string", "enum": ["daily", "weekly", "monthly", "yearly"]},
            "interval": {"type": "integer"},
            "count": {"type": "integer"},
            "until": {"type": "string"}
          },
          "required": ["frequency"]
        }
      },
      "required": ["title"]
    },
    "annotations": {"title": "Create reminder", "readOnlyHint": false, "destructiveHint": false, "openWorldHint": false}
  },
  {
    "name": "update_reminder",
    "description": "Change a reminder, including marking it complete (completed: true) or not. Only the fields you pass change. Pass due as an empty string or null to remove the due date; pass an empty string to clear notes or url.",
    "inputSchema": {
      "type": "object",
      "properties": {
        "reminder_id": {"type": "string"},
        "completed": {"type": "boolean"},
        "title": {"type": "string"},
        "list": {"type": "string", "description": "Move to this list (id or exact name)."},
        "due": {"type": ["string", "null"]},
        "alarm": {"type": "boolean", "description": "When setting a due time, also alert at that time (default true)."},
        "notes": {"type": "string"},
        "priority": {"type": "string", "enum": ["none", "low", "medium", "high"]},
        "url": {"type": "string"},
        "recurrence": {
          "type": ["object", "null"],
          "description": "New repeat rule, or null to stop repeating.",
          "properties": {
            "frequency": {"type": "string", "enum": ["daily", "weekly", "monthly", "yearly"]},
            "interval": {"type": "integer"},
            "count": {"type": "integer"},
            "until": {"type": "string"}
          }
        }
      },
      "required": ["reminder_id"]
    },
    "annotations": {"title": "Update reminder", "readOnlyHint": false, "destructiveHint": true, "idempotentHint": true, "openWorldHint": false}
  },
  {
    "name": "delete_reminder",
    "description": "Delete a reminder permanently. To check one off, use update_reminder with completed: true instead.",
    "inputSchema": {
      "type": "object",
      "properties": {"reminder_id": {"type": "string"}},
      "required": ["reminder_id"]
    },
    "annotations": {"title": "Delete reminder", "readOnlyHint": false, "destructiveHint": true, "idempotentHint": true, "openWorldHint": false}
  }
]
"""#

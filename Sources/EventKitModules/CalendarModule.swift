import BridgeCore
import EventKit
import Foundation

/// Calendar events from every account synced to the Mac (iCloud, Google, Exchange...).
public final class CalendarModule: BridgeModule, @unchecked Sendable {
    public let id = "calendar"
    public let displayName = "Calendar"
    public let summary = "Events in every calendar synced to this Mac (iCloud, Google, Exchange…)"
    public let symbolName = "calendar"
    public let privacySettingsURL: String? = "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars"
    public let instructions = "Calendar: use list_calendars to find ids (unique names also work). Confirm with the user before deleting an event or changing a whole recurring series (span 'future')."

    private let store: EventKitStore

    public init(store: EventKitStore) { self.store = store }

    public func call(_ tool: String, _ args: Args) async throws -> [String: Any] {
        switch tool {
        case "list_calendars": return try await store.listCalendars(.event)
        case "list_events": return try await store.listEvents(args)
        case "create_event": return try await store.createEvent(args)
        case "update_event": return try await store.updateEvent(args)
        case "delete_event": return try await store.deleteEvent(args)
        default: throw ToolError("Unknown tool: \(tool)")
        }
    }

    public func health() async -> ModuleHealth { await store.health(.event) }

    public func requestAccess() async -> ModuleHealth {
        _ = await store.requestAccess(.event)
        return await store.health(.event)
    }

    // Kept as JSON so the schemas read like the MCP spec.
    public let tools = ToolSpec.parse(#"""
    [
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
      }
    ]
    """#)
}

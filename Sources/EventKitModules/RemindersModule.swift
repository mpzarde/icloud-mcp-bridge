import BridgeCore
import EventKit
import Foundation

/// Reminders, including iCloud Reminders (which CalDAV can't reach).
public final class RemindersModule: BridgeModule, @unchecked Sendable {
    public let id = "reminders"
    public let displayName = "Reminders"
    public let summary = "Reminders lists synced to this Mac, including iCloud Reminders"
    public let symbolName = "checklist"
    public let privacySettingsURL: String? = "x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders"
    public let instructions = "Reminders: use list_reminder_lists to find ids. To check a reminder off use update_reminder with completed: true; confirm before deleting."

    private let store: EventKitStore

    public init(store: EventKitStore) { self.store = store }

    public func call(_ tool: String, _ args: Args) async throws -> [String: Any] {
        switch tool {
        case "list_reminder_lists": return try await store.listCalendars(.reminder)
        case "list_reminders": return try await store.listReminders(args)
        case "create_reminder": return try await store.createReminder(args)
        case "update_reminder": return try await store.updateReminder(args)
        case "delete_reminder": return try await store.deleteReminder(args)
        default: throw ToolError("Unknown tool: \(tool)")
        }
    }

    public func health() async -> ModuleHealth { await store.health(.reminder) }

    public func requestAccess() async -> ModuleHealth {
        _ = await store.requestAccess(.reminder)
        return await store.health(.reminder)
    }

    public let tools = ToolSpec.parse(#"""
    [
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
    """#)
}

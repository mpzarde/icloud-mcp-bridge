import BridgeCore
import Foundation

/// iCloud Drive, as synced to this Mac by macOS. Only the iCloud Drive folder
/// (~/Library/Mobile Documents/com~apple~CloudDocs) is reachable; tool paths are
/// relative to it.
public final class DriveModule: BridgeModule, @unchecked Sendable {
    public let id = "drive"
    public let displayName = "iCloud Drive"
    public let summary = "Files and folders in iCloud Drive (including Desktop & Documents, if they sync)"
    public let symbolName = "icloud.and.arrow.down"
    public let defaultAllowWrites = false
    public let privacySettingsURL: String? = "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders"
    public let instructions = "iCloud Drive: paths are relative to the iCloud Drive root, e.g. 'Documents/Notes.txt'; '' is the root. Files that are only in the cloud download on first read, which can take a while. drive_trash moves items to Recently Deleted (recoverable). Confirm with the user before overwriting, moving or trashing."

    private let store: DriveStore

    /// The iCloud Drive folder this module serves (other modules export into it).
    public var root: URL { store.root }

    /// `root` is for development and tests; normally it's the real iCloud Drive folder.
    public init(root: URL? = nil) {
        store = DriveStore(root: root ?? DriveStore.defaultRoot)
    }

    public func call(_ tool: String, _ args: Args) async throws -> [String: Any] {
        switch tool {
        case "drive_list": return try store.list(args)
        case "drive_search": return try store.search(args)
        case "drive_info": return try store.info(args)
        case "drive_read": return try await store.read(args)
        case "drive_download": return try await store.download(args)
        case "drive_write": return try store.write(args)
        case "drive_create_folder": return try store.createFolder(args)
        case "drive_move": return try store.move(args)
        case "drive_trash": return try store.trash(args)
        case "drive_evict": return try store.evict(args)
        default: throw ToolError("Unknown tool: \(tool)")
        }
    }

    public func health() async -> ModuleHealth { await store.health(timeout: 2, useCache: true) }

    /// Reading the folder is what makes macOS ask for permission, so wait for the user.
    public func requestAccess() async -> ModuleHealth { await store.health(timeout: 120, useCache: false) }

    public let tools = ToolSpec.parse(#"""
    [
      {
        "name": "drive_list",
        "description": "List a folder in iCloud Drive. Each entry has name, path, type (file, folder or package, e.g. a Pages document), size, modified, and download state: local, cloud-only or downloading. Use depth > 1 to include subfolders.",
        "inputSchema": {
          "type": "object",
          "properties": {
            "path": {"type": "string", "description": "Folder path relative to the iCloud Drive root. Omit or '' for the root."},
            "depth": {"type": "integer", "description": "1 = this folder only (default), up to 5."},
            "include_hidden": {"type": "boolean", "description": "Include dot files (default false)."},
            "limit": {"type": "integer", "description": "Max entries (default 200, max 2000)."}
          }
        },
        "annotations": {"title": "List iCloud Drive folder", "readOnlyHint": true, "openWorldHint": false}
      },
      {
        "name": "drive_search",
        "description": "Find files and folders in iCloud Drive with Spotlight (cloud-only files included), newest first. Filter by name, text inside the file (content), extension or date. Give at least one filter. Files changed in the last few minutes may not be indexed yet.",
        "inputSchema": {
          "type": "object",
          "properties": {
            "query": {"type": "string", "description": "Case-insensitive text to match in the name."},
            "content": {"type": "string", "description": "Text to find inside documents (Spotlight's index of file contents)."},
            "path": {"type": "string", "description": "Folder to search in (default: all of iCloud Drive)."},
            "extensions": {"type": "array", "items": {"type": "string"}, "description": "e.g. [\"pdf\", \"docx\"]"},
            "type": {"type": "string", "enum": ["file", "folder", "any"], "description": "Default 'any'."},
            "modified_after": {"type": "string", "description": "ISO 8601 date or date-time."},
            "modified_before": {"type": "string"},
            "limit": {"type": "integer", "description": "Max results (default 50, max 500)."}
          }
        },
        "annotations": {"title": "Search iCloud Drive", "readOnlyHint": true, "openWorldHint": false}
      },
      {
        "name": "drive_info",
        "description": "Details about one file or folder in iCloud Drive: size, dates, content type, download and upload state, sharing, conflicts, and for folders the number of items.",
        "inputSchema": {
          "type": "object",
          "properties": {"path": {"type": "string"}},
          "required": ["path"]
        },
        "annotations": {"title": "iCloud Drive item info", "readOnlyHint": true, "openWorldHint": false}
      },
      {
        "name": "drive_read",
        "description": "Read a file from iCloud Drive, downloading it first if it's only in the cloud. With as='auto' (default): text files come back as text, PDFs and Word/RTF documents as extracted text, images as an image (resized JPEG). Other files need as='base64'. Long content is cut at max_bytes; continue with offset = next_offset.",
        "inputSchema": {
          "type": "object",
          "properties": {
            "path": {"type": "string"},
            "as": {"type": "string", "enum": ["auto", "text", "base64"], "description": "Default 'auto'."},
            "offset": {"type": "integer", "description": "Bytes (text, base64) or characters (extracted text) to skip. Default 0."},
            "max_bytes": {"type": "integer", "description": "Max bytes or characters to return (default 200000, max 3000000)."}
          },
          "required": ["path"]
        },
        "annotations": {"title": "Read iCloud Drive file", "readOnlyHint": true, "openWorldHint": false}
      },
      {
        "name": "drive_download",
        "description": "Download a cloud-only file or folder from iCloud to this Mac so it reads quickly later. With wait=true (files only) it returns once the file is local.",
        "inputSchema": {
          "type": "object",
          "properties": {
            "path": {"type": "string"},
            "wait": {"type": "boolean", "description": "Wait until a file is downloaded (default false)."}
          },
          "required": ["path"]
        },
        "annotations": {"title": "Download from iCloud", "readOnlyHint": true, "openWorldHint": false}
      },
      {
        "name": "drive_write",
        "description": "Create a file in iCloud Drive, or replace one with overwrite=true. Content is text (UTF-8) unless encoding='base64'. Missing parent folders are created. Requests are limited to about 3 MB of base64.",
        "inputSchema": {
          "type": "object",
          "properties": {
            "path": {"type": "string"},
            "content": {"type": "string"},
            "encoding": {"type": "string", "enum": ["text", "base64"], "description": "Default 'text'."},
            "overwrite": {"type": "boolean", "description": "Replace an existing file (default false)."}
          },
          "required": ["path", "content"]
        },
        "annotations": {"title": "Write iCloud Drive file", "readOnlyHint": false, "destructiveHint": true, "openWorldHint": false}
      },
      {
        "name": "drive_create_folder",
        "description": "Create a folder (and any missing parents) in iCloud Drive. Succeeds if it already exists.",
        "inputSchema": {
          "type": "object",
          "properties": {"path": {"type": "string"}},
          "required": ["path"]
        },
        "annotations": {"title": "Create iCloud Drive folder", "readOnlyHint": false, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false}
      },
      {
        "name": "drive_move",
        "description": "Move or rename a file or folder within iCloud Drive. If 'to' is an existing folder, the item moves into it. An existing destination file is only replaced with overwrite=true (the old one goes to Recently Deleted).",
        "inputSchema": {
          "type": "object",
          "properties": {
            "from": {"type": "string"},
            "to": {"type": "string"},
            "overwrite": {"type": "boolean", "description": "Default false."}
          },
          "required": ["from", "to"]
        },
        "annotations": {"title": "Move or rename in iCloud Drive", "readOnlyHint": false, "destructiveHint": true, "openWorldHint": false}
      },
      {
        "name": "drive_trash",
        "description": "Move a file or folder to the Trash (iCloud Drive's Recently Deleted, recoverable for 30 days). There is no permanent delete.",
        "inputSchema": {
          "type": "object",
          "properties": {"path": {"type": "string"}},
          "required": ["path"]
        },
        "annotations": {"title": "Trash iCloud Drive item", "readOnlyHint": false, "destructiveHint": true, "idempotentHint": true, "openWorldHint": false}
      },
      {
        "name": "drive_evict",
        "description": "Remove the downloaded copy of a file or folder from this Mac to free space. It stays in iCloud (cloud-only) and downloads again when read. Fails if it hasn't finished uploading.",
        "inputSchema": {
          "type": "object",
          "properties": {"path": {"type": "string"}},
          "required": ["path"]
        },
        "annotations": {"title": "Remove download", "readOnlyHint": false, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false}
      }
    ]
    """#)
}

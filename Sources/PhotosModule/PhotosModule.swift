import BridgeCore
import Foundation

/// The Photos library on this Mac (iCloud Photos, if it syncs here), through PhotoKit.
/// Off by default: photos are personal, so the user turns this on deliberately.
public final class PhotosModule: BridgeModule, @unchecked Sendable {
    public let id = "photos"
    public let displayName = "Photos"
    public let summary = "Search and view the Photos library (iCloud Photos, if it syncs to this Mac)"
    public let symbolName = "photo.on.rectangle"
    public let defaultEnabled = false
    public let defaultAllowWrites = false
    public let privacySettingsURL: String? = "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos"
    public let instructions = "Photos: find photos with photos_search (date, place, kind, favorites, album); pass preview: true or use photos_contact_sheet to see thumbnails, then photos_get for a larger view. People and faces can't be searched. Photos may download from iCloud on first view."

    private let store: PhotosStore

    /// `driveRoot` and `driveWriteCheck` let photos_export write into iCloud Drive
    /// only when the iCloud Drive module allows changes (the check returns why not, or nil).
    public init(driveRoot: URL, driveWriteCheck: @escaping @Sendable () -> String?) {
        store = PhotosStore(driveRoot: driveRoot, driveWriteCheck: driveWriteCheck)
    }

    public func call(_ tool: String, _ args: Args) async throws -> [String: Any] {
        switch tool {
        case "photos_search": return try await store.search(args)
        case "photos_get": return try await store.get(args)
        case "photos_contact_sheet": return try await store.contactSheet(args)
        case "photos_albums": return try store.albums(args)
        case "photos_stats": return try store.stats(args)
        case "photos_create_album": return try await store.createAlbum(args)
        case "photos_add_to_album": return try await store.addToAlbum(args)
        case "photos_set_favorite": return try await store.setFavorite(args)
        case "photos_export": return try await store.export(args)
        default: throw ToolError("Unknown tool: \(tool)")
        }
    }

    public func health() async -> ModuleHealth { store.health() }

    public func requestAccess() async -> ModuleHealth {
        await store.requestAccess()
        return store.health()
    }

    public let tools = ToolSpec.parse(#"""
    [
      {
        "name": "photos_search",
        "description": "Find photos and videos in the Photos library, newest first. Filters combine: date range, place (a place name, or latitude/longitude, within radius_km), media type, kinds, favorites, album. People and faces can't be searched. Returns ids for photos_get. With preview: true, also returns a numbered contact sheet image of the first results (numbers match result order).",
        "inputSchema": {
          "type": "object",
          "properties": {
            "start": {"type": "string", "description": "Taken on or after, e.g. 2026-08-01 or 2026-08-01T09:00"},
            "end": {"type": "string", "description": "Taken on or before; a bare date includes that day."},
            "near": {"type": "string", "description": "Place name, e.g. 'Banff, Alberta' (looked up with Apple's geocoder)."},
            "latitude": {"type": "number"},
            "longitude": {"type": "number"},
            "radius_km": {"type": "number", "description": "Distance from the place (default: the place's size, at least 5 km; 25 km for coordinates)."},
            "media_type": {"type": "string", "enum": ["photo", "video", "any"], "description": "Default 'any'."},
            "kinds": {"type": "array", "items": {"type": "string", "enum": ["screenshot", "selfie", "live", "portrait", "panorama", "hdr", "slomo", "timelapse"]}, "description": "Match any of these."},
            "favorites": {"type": "boolean", "description": "Only favorites."},
            "album": {"type": "string", "description": "Album id or exact name (see photos_albums)."},
            "oldest_first": {"type": "boolean"},
            "limit": {"type": "integer", "description": "Max results (default 50, max 500)."},
            "preview": {"type": "boolean", "description": "Also return a contact sheet of the first results (up to 30)."}
          }
        },
        "annotations": {"title": "Search photos", "readOnlyHint": true, "openWorldHint": false}
      },
      {
        "name": "photos_get",
        "description": "One photo as an image you can see (resized JPEG; for videos, a frame), with its date, place, size, kind, favorite state and albums. Set details: true for camera information (downloads the original if it's in iCloud).",
        "inputSchema": {
          "type": "object",
          "properties": {
            "id": {"type": "string"},
            "size": {"type": "string", "enum": ["small", "medium", "large"], "description": "512, 1024 or 1568 px on the long edge (default large)."},
            "details": {"type": "boolean", "description": "Include camera, lens and exposure (default false)."}
          },
          "required": ["id"]
        },
        "annotations": {"title": "Get photo", "readOnlyHint": true, "openWorldHint": false}
      },
      {
        "name": "photos_contact_sheet",
        "description": "A numbered grid of thumbnails (up to 30) in one image, to look through photos quickly. Numbers follow the order of ids.",
        "inputSchema": {
          "type": "object",
          "properties": {"ids": {"type": "array", "items": {"type": "string"}}},
          "required": ["ids"]
        },
        "annotations": {"title": "Contact sheet", "readOnlyHint": true, "openWorldHint": false}
      },
      {
        "name": "photos_albums",
        "description": "List albums: your albums, shared albums and smart albums (Favorites, Screenshots, Selfies, Videos...), with ids and item counts.",
        "inputSchema": {
          "type": "object",
          "properties": {
            "include_empty": {"type": "boolean", "description": "Include albums with no items (default false)."}
          }
        },
        "annotations": {"title": "List albums", "readOnlyHint": true, "openWorldHint": false}
      },
      {
        "name": "photos_stats",
        "description": "Library totals: photos, videos, favorites, and counts per year.",
        "inputSchema": {"type": "object", "properties": {}},
        "annotations": {"title": "Library stats", "readOnlyHint": true, "openWorldHint": false}
      },
      {
        "name": "photos_create_album",
        "description": "Create an album in Photos (optionally adding photos to it). Returns its id.",
        "inputSchema": {
          "type": "object",
          "properties": {
            "name": {"type": "string"},
            "ids": {"type": "array", "items": {"type": "string"}, "description": "Photos to add."}
          },
          "required": ["name"]
        },
        "annotations": {"title": "Create album", "readOnlyHint": false, "destructiveHint": false, "openWorldHint": false}
      },
      {
        "name": "photos_add_to_album",
        "description": "Add photos to one of your albums (by id or exact name).",
        "inputSchema": {
          "type": "object",
          "properties": {
            "album": {"type": "string"},
            "ids": {"type": "array", "items": {"type": "string"}}
          },
          "required": ["album", "ids"]
        },
        "annotations": {"title": "Add to album", "readOnlyHint": false, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false}
      },
      {
        "name": "photos_set_favorite",
        "description": "Mark photos as favorites, or unmark them.",
        "inputSchema": {
          "type": "object",
          "properties": {
            "ids": {"type": "array", "items": {"type": "string"}},
            "favorite": {"type": "boolean", "description": "Default true."}
          },
          "required": ["ids"]
        },
        "annotations": {"title": "Set favorite", "readOnlyHint": false, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false}
      },
      {
        "name": "photos_export",
        "description": "Save full-quality files of photos or videos into a folder in iCloud Drive (downloads from iCloud if needed). Needs the iCloud Drive service with changes allowed. version 'current' includes edits; 'original' is the file as taken.",
        "inputSchema": {
          "type": "object",
          "properties": {
            "ids": {"type": "array", "items": {"type": "string"}, "description": "Up to 50."},
            "folder": {"type": "string", "description": "iCloud Drive folder (default 'Photos Export'); created if missing."},
            "version": {"type": "string", "enum": ["current", "original"], "description": "Default 'current'."}
          },
          "required": ["ids"]
        },
        "annotations": {"title": "Export to iCloud Drive", "readOnlyHint": false, "destructiveHint": false, "openWorldHint": false}
      }
    ]
    """#)
}

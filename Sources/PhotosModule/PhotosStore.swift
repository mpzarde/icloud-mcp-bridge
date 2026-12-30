import AppKit
import BridgeCore
import CoreLocation
import Foundation
import ImageIO
import Photos

final class PhotosStore: @unchecked Sendable {
    private let driveRoot: URL
    /// The only folder export writes to.
    static let exportFolderName = "Photos Export"
    private var library: PHPhotoLibrary { PHPhotoLibrary.shared() }

    init(driveRoot: URL) {
        self.driveRoot = driveRoot
    }

    // MARK: - Permission and health

    private static func statusName(_ status: PHAuthorizationStatus) -> String {
        switch status {
        case .authorized: return "full access"
        case .limited: return "limited (selected photos only)"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "not determined"
        @unknown default: return "unknown"
        }
    }

    func requestAccess() async {
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
            _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
    }

    private func ensureAccess() throws {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else {
            throw ToolError("Photos access is \(Self.statusName(status)). On the Mac, open iCloud MCP Bridge > Services to grant it, or turn it on in System Settings > Privacy & Security > Photos.")
        }
    }

    func health() -> ModuleHealth {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        let permission = Self.statusName(status)
        switch status {
        case .authorized, .limited:
            let options = PHFetchOptions()
            let total = PHAsset.fetchAssets(with: options).count
            let shared = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumCloudShared, options: nil).count
            var details = ["\(total) photos and videos (Hidden excluded)"]
            if shared > 0 { details.append("\(shared) shared albums (iCloud)") }
            details.append("macOS has no public way to confirm iCloud Photos is on; photos stored only in iCloud download when viewed.")
            if status == .limited { details.append("Only the photos you selected are visible. Allow full access in System Settings > Privacy & Security > Photos.") }
            return ModuleHealth(state: status == .limited ? .warning : .ok,
                                summary: "\(status == .limited ? "Limited" : "Full") access · \(total) items",
                                permission: permission, iCloudConnected: shared > 0 ? true : nil, details: details)
        case .notDetermined:
            return ModuleHealth(state: .warning, summary: "Photos access: not determined", permission: permission,
                                canRequestAccess: true, details: ["Click Request Access to show the macOS prompt."])
        default:
            return ModuleHealth(state: .error, summary: "Photos access: \(permission)", permission: permission,
                                details: ["Turn on iCloud MCP Bridge in System Settings > Privacy & Security > Photos."])
        }
    }

    // MARK: - Search

    private struct Place {
        let location: CLLocation
        let radiusKm: Double
        let label: String
    }

    func search(_ args: Args) async throws -> [String: Any] {
        try ensureAccess()
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: args.bool("oldest_first") == true)]
        var predicates: [NSPredicate] = []
        if let start = try DateUtil.rangeStart(args.string("start"), field: "start") {
            predicates.append(NSPredicate(format: "creationDate >= %@", start as NSDate))
        }
        if let end = try DateUtil.rangeEnd(args.string("end"), field: "end") {
            predicates.append(NSPredicate(format: "creationDate <= %@", end as NSDate))
        }
        switch (args.string("media_type") ?? "any").lowercased() {
        case "photo": predicates.append(NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue))
        case "video": predicates.append(NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue))
        case "any": break
        default: throw ToolError("'media_type' must be photo, video or any")
        }
        if args.bool("favorites") == true { predicates.append(NSPredicate(format: "isFavorite == YES")) }
        if !predicates.isEmpty { options.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates) }

        let kinds = Set((args.stringArray("kinds") ?? []).map { $0.lowercased() })
        let known: Set<String> = ["screenshot", "selfie", "live", "portrait", "panorama", "hdr", "slomo", "timelapse"]
        if let bad = kinds.subtracting(known).first { throw ToolError("Unknown kind '\(bad)'. Use: \(known.sorted().joined(separator: ", "))") }
        let selfies = kinds.contains("selfie") ? selfieIDs() : []

        let place = try await resolvePlace(args)
        let fetch: PHFetchResult<PHAsset>
        var albumInfo: [String: Any]?
        if let ref = nonEmpty(args.string("album")) {
            let album = try findAlbum(ref)
            fetch = PHAsset.fetchAssets(in: album, options: options)
            albumInfo = ["id": album.localIdentifier, "name": album.localizedTitle ?? ""]
        } else {
            fetch = PHAsset.fetchAssets(with: options)
        }

        let limit = min(max(args.int("limit") ?? 50, 1), 500)
        var results: [PHAsset] = []
        var total = 0
        fetch.enumerateObjects { asset, _, _ in
            if !kinds.isEmpty && !Self.matches(asset, kinds: kinds, selfies: selfies) { return }
            if let place {
                guard let location = asset.location,
                      location.distance(from: place.location) <= place.radiusKm * 1000 else { return }
            }
            total += 1
            if results.count < limit { results.append(asset) }
        }

        var result: [String: Any] = [
            "count": results.count,
            "total_matches": total,
            "truncated": total > results.count,
            "results": results.map { Self.assetDict($0) },
        ]
        if let place {
            result["place"] = ["name": place.label, "latitude": decimal(place.location.coordinate.latitude, 5),
                               "longitude": decimal(place.location.coordinate.longitude, 5), "radius_km": decimal(place.radiusKm, 1)]
            result["note"] = "Only photos with a saved location can match a place."
        }
        if let albumInfo { result["album"] = albumInfo }
        if args.bool("preview") == true, !results.isEmpty {
            let sheet = try await renderContactSheet(Array(results.prefix(30)))
            result["preview_count"] = min(results.count, 30)
            result[MCPContent.key] = [MCPContent.image(base64: sheet.base64EncodedString(), mimeType: "image/jpeg")]
        }
        return result
    }

    private static func matches(_ asset: PHAsset, kinds: Set<String>, selfies: Set<String>) -> Bool {
        let s = asset.mediaSubtypes
        return kinds.contains { kind in
            switch kind {
            case "screenshot": return s.contains(.photoScreenshot)
            case "live": return s.contains(.photoLive)
            case "portrait": return s.contains(.photoDepthEffect)
            case "panorama": return s.contains(.photoPanorama)
            case "hdr": return s.contains(.photoHDR)
            case "slomo": return s.contains(.videoHighFrameRate)
            case "timelapse": return s.contains(.videoTimelapse)
            case "selfie": return selfies.contains(asset.localIdentifier)
            default: return false
            }
        }
    }

    private func selfieIDs() -> Set<String> {
        guard let album = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .smartAlbumSelfPortraits, options: nil).firstObject else {
            return []
        }
        var ids = Set<String>()
        PHAsset.fetchAssets(in: album, options: nil).enumerateObjects { asset, _, _ in ids.insert(asset.localIdentifier) }
        return ids
    }

    private func resolvePlace(_ args: Args) async throws -> Place? {
        let radius = (args.raw["radius_km"] as? NSNumber)?.doubleValue
        if let lat = (args.raw["latitude"] as? NSNumber)?.doubleValue, let lon = (args.raw["longitude"] as? NSNumber)?.doubleValue {
            guard (-90...90).contains(lat), (-180...180).contains(lon) else { throw ToolError("latitude/longitude out of range") }
            return Place(location: CLLocation(latitude: lat, longitude: lon), radiusKm: max(radius ?? 25, 0.1),
                         label: String(format: "%.4f, %.4f", lat, lon))
        }
        guard let name = nonEmpty(args.string("near")) else { return nil }
        let placemarks: [CLPlacemark]
        do {
            placemarks = try await CLGeocoder().geocodeAddressString(name)
        } catch {
            throw ToolError("Couldn't find the place '\(name)'. Try a fuller name, or pass latitude and longitude.")
        }
        guard let placemark = placemarks.first, let location = placemark.location else {
            throw ToolError("Couldn't find the place '\(name)'.")
        }
        let regionKm = ((placemark.region as? CLCircularRegion)?.radius ?? 0) / 1000
        let label = [placemark.name, placemark.locality, placemark.administrativeArea, placemark.country]
            .compactMap { $0 }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }.joined(separator: ", ")
        return Place(location: location, radiusKm: max(radius ?? max(regionKm, 5), 0.1), label: label)
    }

    // MARK: - Single photo

    func get(_ args: Args) async throws -> [String: Any] {
        try ensureAccess()
        let asset = try findAsset(try args.requiredString("id"))
        let pixels: Int
        switch (args.string("size") ?? "large").lowercased() {
        case "small": pixels = 512
        case "medium": pixels = 1024
        case "large": pixels = Images.maxPixels
        default: throw ToolError("'size' must be small, medium or large")
        }
        var result = Self.assetDict(asset)
        var albums: [[String: String]] = []
        PHAssetCollection.fetchAssetCollectionsContaining(asset, with: .album, options: nil).enumerateObjects { album, _, _ in
            albums.append(["id": album.localIdentifier, "name": album.localizedTitle ?? ""])
        }
        if !albums.isEmpty { result["albums"] = albums }
        if args.bool("details") == true, asset.mediaType == .image {
            result["camera"] = try await cameraDetails(asset)
        }
        if asset.mediaType == .video { result["note"] = "This is a video; the image is a single frame." }

        let image = try await requestImage(asset, pixels: pixels, fill: false, timeout: 90)
        guard let jpeg = Images.jpeg(image) else { throw ToolError("Couldn't encode the image.") }
        result["image_width"] = image.width
        result["image_height"] = image.height
        result[MCPContent.key] = [MCPContent.image(base64: jpeg.base64EncodedString(), mimeType: "image/jpeg")]
        return result
    }

    private func cameraDetails(_ asset: PHAsset) async throws -> [String: Any] {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.version = .original
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, info in
                if let data { continuation.resume(returning: data) } else {
                    continuation.resume(throwing: ToolError("Couldn't read the original: \((info?[PHImageErrorKey] as? Error)?.localizedDescription ?? "unavailable")"))
                }
            }
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return [:] }
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let fields: [String: Any?] = [
            "make": tiff[kCGImagePropertyTIFFMake],
            "model": tiff[kCGImagePropertyTIFFModel],
            "lens": exif[kCGImagePropertyExifLensModel],
            "focal_length_mm": (exif[kCGImagePropertyExifFocalLength] as? Double).map { decimal($0, 2) },
            "aperture": (exif[kCGImagePropertyExifFNumber] as? Double).map { "f/" + String(format: "%g", ($0 * 100).rounded() / 100) },
            "exposure": (exif[kCGImagePropertyExifExposureTime] as? Double).map { $0 >= 1 ? String(format: "%gs", $0) : "1/\(Int((1 / $0).rounded()))s" },
            "iso": (exif[kCGImagePropertyExifISOSpeedRatings] as? [Any])?.first,
            "original_bytes": data.count,
        ]
        return fields.compactMapValues { $0 }
    }

    func contactSheet(_ args: Args) async throws -> [String: Any] {
        try ensureAccess()
        let ids = args.stringArray("ids") ?? []
        guard !ids.isEmpty else { throw ToolError("'ids' is required") }
        guard ids.count <= 30 else { throw ToolError("At most 30 ids per contact sheet.") }
        let assets = try ids.map(findAsset)
        let sheet = try await renderContactSheet(assets)
        return [
            "count": assets.count,
            "items": assets.enumerated().map { index, asset in ["number": index + 1, "id": asset.localIdentifier] },
            MCPContent.key: [MCPContent.image(base64: sheet.base64EncodedString(), mimeType: "image/jpeg")],
        ]
    }

    // MARK: - Albums and stats

    func albums(_ args: Args) throws -> [String: Any] {
        try ensureAccess()
        let includeEmpty = args.bool("include_empty") == true
        var output: [[String: Any]] = []
        func add(_ type: PHAssetCollectionType, _ subtype: PHAssetCollectionSubtype, kind: String) {
            PHAssetCollection.fetchAssetCollections(with: type, subtype: subtype, options: nil).enumerateObjects { album, _, _ in
                if album.assetCollectionSubtype == .smartAlbumAllHidden || album.assetCollectionSubtype.rawValue == 1000000201 { return } // Hidden, Recently Deleted
                let count = PHAsset.fetchAssets(in: album, options: nil).count
                guard includeEmpty || count > 0 else { return }
                var entry: [String: Any] = ["id": album.localIdentifier, "name": album.localizedTitle ?? "", "kind": kind, "count": count]
                if kind == "album", album.assetCollectionSubtype == .albumCloudShared { entry["kind"] = "shared" }
                if album.canPerform(.addContent) { entry["can_add"] = true }
                output.append(entry)
            }
        }
        add(.album, .any, kind: "album")
        add(.smartAlbum, .any, kind: "smart")
        return ["count": output.count, "albums": output]
    }

    func stats(_ args: Args) throws -> [String: Any] {
        try ensureAccess()
        var photos = 0, videos = 0, favorites = 0, located = 0
        var years: [String: Int] = [:]
        let calendar = Calendar.current
        PHAsset.fetchAssets(with: nil).enumerateObjects { asset, _, _ in
            if asset.mediaType == .video { videos += 1 } else if asset.mediaType == .image { photos += 1 }
            if asset.isFavorite { favorites += 1 }
            if asset.location != nil { located += 1 }
            if let date = asset.creationDate { years[String(calendar.component(.year, from: date)), default: 0] += 1 }
        }
        let albums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil).count
        return ["photos": photos, "videos": videos, "favorites": favorites, "with_location": located,
                "albums": albums, "by_year": years]
    }

    // MARK: - Changes

    func createAlbum(_ args: Args) async throws -> [String: Any] {
        try ensureAccess()
        let name = try args.requiredString("name")
        let assets = try (args.stringArray("ids") ?? []).map(findAsset)
        var placeholderID: String?
        do {
            try await library.performChanges {
                let request = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: name)
                if !assets.isEmpty { request.addAssets(assets as NSArray) }
                placeholderID = request.placeholderForCreatedAssetCollection.localIdentifier
            }
        } catch {
            throw ToolError("Photos didn't create the album: \(error.localizedDescription)")
        }
        return ["created": true, "album": ["id": placeholderID ?? "", "name": name], "added": assets.count]
    }

    func addToAlbum(_ args: Args) async throws -> [String: Any] {
        try ensureAccess()
        let album = try findAlbum(try args.requiredString("album"))
        guard album.canPerform(.addContent) else {
            throw ToolError("'\(album.localizedTitle ?? "")' doesn't accept photos (smart and shared albums can't be changed here).")
        }
        let assets = try (args.stringArray("ids") ?? []).map(findAsset)
        guard !assets.isEmpty else { throw ToolError("'ids' is required") }
        do {
            try await library.performChanges {
                PHAssetCollectionChangeRequest(for: album)?.addAssets(assets as NSArray)
            }
        } catch {
            throw ToolError("Photos didn't add them: \(error.localizedDescription)")
        }
        return ["added": assets.count, "album": ["id": album.localIdentifier, "name": album.localizedTitle ?? ""]]
    }

    func setFavorite(_ args: Args) async throws -> [String: Any] {
        try ensureAccess()
        let assets = try (args.stringArray("ids") ?? []).map(findAsset)
        guard !assets.isEmpty else { throw ToolError("'ids' is required") }
        let favorite = args.bool("favorite") ?? true
        do {
            try await library.performChanges {
                for asset in assets { PHAssetChangeRequest(for: asset).isFavorite = favorite }
            }
        } catch {
            throw ToolError("Photos didn't change them: \(error.localizedDescription)")
        }
        return ["updated": assets.count, "favorite": favorite]
    }

    func export(_ args: Args) async throws -> [String: Any] {
        try ensureAccess()
        let ids = args.stringArray("ids") ?? []
        guard !ids.isEmpty else { throw ToolError("'ids' is required") }
        guard ids.count <= 50 else { throw ToolError("At most 50 items per export.") }
        let original = (args.string("version") ?? "current").lowercased() == "original"

        let folder = try Self.exportFolder(in: driveRoot)

        var saved: [[String: Any]] = []
        var failed: [[String: String]] = []
        for id in ids {
            do {
                let asset = try findAsset(id)
                let resource = try pickResource(asset, original: original)
                let target = Self.uniqueURL(in: folder, name: resource.originalFilename)
                let options = PHAssetResourceRequestOptions()
                options.isNetworkAccessAllowed = true
                try await PHAssetResourceManager.default().writeData(for: resource, toFile: target, options: options)
                let size = (try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                saved.append(["id": id, "path": String(target.path.dropFirst(driveRoot.path.count + 1)), "bytes": size])
            } catch {
                failed.append(["id": id, "error": (error as? ToolError)?.description ?? error.localizedDescription])
            }
        }
        return ["saved": saved, "failed": failed, "folder": Self.exportFolderName]
    }

    /// The export folder, created if missing. Refuses when iCloud Drive isn't on this
    /// Mac (rather than making a folder that never syncs) and when the folder is a
    /// file or a link, which could lead anywhere.
    static func exportFolder(in root: URL) throws -> URL {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ToolError("Can't export: iCloud Drive isn't set up on this Mac.")
        }
        let folder = root.appendingPathComponent(exportFolderName, isDirectory: true)
        if let type = (try? fm.attributesOfItem(atPath: folder.path))?[.type] as? FileAttributeType {
            guard type == .typeDirectory else {
                throw ToolError("Can't export: '\(exportFolderName)' in iCloud Drive isn't a regular folder.")
            }
        } else {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        return folder
    }

    private func pickResource(_ asset: PHAsset, original: Bool) throws -> PHAssetResource {
        let resources = PHAssetResource.assetResources(for: asset)
        let preferred: [PHAssetResourceType] = asset.mediaType == .video
            ? (original ? [.video] : [.fullSizeVideo, .video])
            : (original ? [.photo] : [.fullSizePhoto, .photo])
        for type in preferred {
            if let resource = resources.first(where: { $0.type == type }) { return resource }
        }
        guard let any = resources.first else { throw ToolError("No file found for this item.") }
        return any
    }

    static func uniqueURL(in folder: URL, name: String) -> URL {
        let name = name.replacingOccurrences(of: "/", with: "-") // stay in the folder
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = folder.appendingPathComponent(name)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent(ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)")
            n += 1
        }
        return candidate
    }

    // MARK: - Lookup helpers

    private func findAsset(_ id: String) throws -> PHAsset {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
            throw ToolError("No photo with id '\(id)'. Use photos_search to find ids.")
        }
        return asset
    }

    private func findAlbum(_ ref: String) throws -> PHAssetCollection {
        if let byID = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [ref], options: nil).firstObject {
            return byID
        }
        var matches: [PHAssetCollection] = []
        for type in [PHAssetCollectionType.album, .smartAlbum] {
            PHAssetCollection.fetchAssetCollections(with: type, subtype: .any, options: nil).enumerateObjects { album, _, _ in
                if album.localizedTitle?.caseInsensitiveCompare(ref) == .orderedSame { matches.append(album) }
            }
        }
        if matches.count == 1 { return matches[0] }
        if matches.count > 1 { throw ToolError("'\(ref)' matches \(matches.count) albums; pass the id from photos_albums.") }
        throw ToolError("No album named or with id '\(ref)'. Use photos_albums to see them.")
    }

    static func assetDict(_ asset: PHAsset) -> [String: Any] {
        var kinds: [String] = []
        let s = asset.mediaSubtypes
        if s.contains(.photoScreenshot) { kinds.append("screenshot") }
        if s.contains(.photoLive) { kinds.append("live") }
        if s.contains(.photoDepthEffect) { kinds.append("portrait") }
        if s.contains(.photoPanorama) { kinds.append("panorama") }
        if s.contains(.photoHDR) { kinds.append("hdr") }
        if s.contains(.videoHighFrameRate) { kinds.append("slomo") }
        if s.contains(.videoTimelapse) { kinds.append("timelapse") }
        var fields: [String: Any?] = [
            "id": asset.localIdentifier,
            "date": asset.creationDate.map(DateUtil.iso),
            "type": asset.mediaType == .video ? "video" : (asset.mediaType == .image ? "photo" : "other"),
            "width": asset.pixelWidth,
            "height": asset.pixelHeight,
            "favorite": asset.isFavorite ? true : nil,
            "kinds": kinds.isEmpty ? nil : kinds,
            "duration_seconds": asset.mediaType == .video ? decimal(asset.duration, 1) : nil,
        ]
        if let location = asset.location {
            fields["location"] = ["latitude": decimal(location.coordinate.latitude, 5),
                                  "longitude": decimal(location.coordinate.longitude, 5)]
        }
        return fields.compactMapValues { $0 }
    }

    // MARK: - Images

    /// A rendered image of the asset (downloads from iCloud if needed).
    private func requestImage(_ asset: PHAsset, pixels: Int, fill: Bool, timeout: TimeInterval) async throws -> CGImage {
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .exact
        options.isNetworkAccessAllowed = true
        let manager = PHImageManager.default()
        let once = Once()
        return try await withCheckedThrowingContinuation { continuation in
            let requestID = manager.requestImage(for: asset, targetSize: CGSize(width: pixels, height: pixels),
                                                 contentMode: fill ? .aspectFill : .aspectFit, options: options) { image, info in
                if (info?[PHImageResultIsDegradedKey] as? Bool) == true { return }
                guard once.claim() else { return }
                if let cg = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                    continuation.resume(returning: cg)
                } else {
                    let error = (info?[PHImageErrorKey] as? Error)?.localizedDescription ?? "no image"
                    continuation.resume(throwing: ToolError("Couldn't load the photo: \(error)"))
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                guard once.claim() else { return }
                manager.cancelImageRequest(requestID)
                continuation.resume(throwing: ToolError("The photo is still downloading from iCloud after \(Int(timeout))s. Try again shortly."))
            }
        }
    }

    /// A numbered grid of square thumbnails, 6 across, about 1.5k px wide.
    private func renderContactSheet(_ assets: [PHAsset]) async throws -> Data {
        let columns = min(6, max(assets.count, 1))
        let rows = Int((Double(assets.count) / Double(columns)).rounded(.up))
        let cell = 252, gap = 4
        let width = columns * cell + (columns + 1) * gap
        let height = rows * cell + (rows + 1) * gap
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw ToolError("Couldn't draw the contact sheet.")
        }
        context.setFillColor(CGColor(gray: 0.12, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        for (index, asset) in assets.enumerated() {
            let column = index % columns, row = index / columns
            // CoreGraphics' origin is bottom-left; lay out rows from the top.
            let rect = CGRect(x: gap + column * (cell + gap), y: height - (row + 1) * (cell + gap), width: cell, height: cell)
            if let image = try? await requestImage(asset, pixels: cell, fill: true, timeout: 20) {
                context.saveGState()
                context.clip(to: rect)
                let scale = max(CGFloat(cell) / CGFloat(image.width), CGFloat(cell) / CGFloat(image.height))
                let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
                context.draw(image, in: CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2,
                                               width: size.width, height: size.height))
                context.restoreGState()
            } else {
                context.setFillColor(CGColor(gray: 0.3, alpha: 1))
                context.fill(rect)
            }
            var label = "\(index + 1)"
            if asset.mediaType == .video {
                let seconds = Int(asset.duration.rounded())
                label += String(format: " ▶ %d:%02d", seconds / 60, seconds % 60)
            }
            drawBadge(label, in: context, at: CGPoint(x: rect.minX + 6, y: rect.maxY - 6))
        }
        guard let image = context.makeImage(), let jpeg = Images.jpeg(image, quality: 0.8) else {
            throw ToolError("Couldn't encode the contact sheet.")
        }
        return jpeg
    }

    private func drawBadge(_ text: String, in context: CGContext, at topLeft: CGPoint) {
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 22, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        let box = CGRect(x: topLeft.x, y: topLeft.y - bounds.height - 10, width: bounds.width + 14, height: bounds.height + 10)
        context.setFillColor(CGColor(gray: 0, alpha: 0.65))
        context.addPath(CGPath(roundedRect: box, cornerWidth: 6, cornerHeight: 6, transform: nil))
        context.fillPath()
        context.textPosition = CGPoint(x: box.minX + 7, y: box.minY + 5 - bounds.minY)
        CTLineDraw(line, context)
    }
}

/// A rounded number that JSONSerialization writes exactly (21.8, not 21.800000000000001).
func decimal(_ value: Double, _ places: Int) -> NSDecimalNumber {
    NSDecimalNumber(string: String(format: "%.\(places)f", value))
}

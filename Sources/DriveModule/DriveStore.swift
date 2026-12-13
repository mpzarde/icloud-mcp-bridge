import AppKit
import BridgeCore
import CoreServices
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

/// File operations confined to one root folder (the iCloud Drive folder).
final class DriveStore: @unchecked Sendable {
    static var defaultRoot: URL {
        Paths.home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
    }

    let root: URL
    private let fm = FileManager.default
    private let probe = AccessProbe()
    private let spotlightCheck = SpotlightCheck()

    init(root: URL) {
        self.root = root.standardizedFileURL
    }

    private var resolvedRoot: URL { root.resolvingSymlinksInPath() }

    // MARK: - Paths

    /// Turns a tool path into a URL inside the root. Accepts "Documents/a.txt",
    /// "/Documents/a.txt", "iCloud Drive/Documents/a.txt" or an absolute path
    /// inside the root. Anything that would leave the root is refused.
    func resolve(_ input: String?, mustExist: Bool = true) throws -> URL {
        var path = (input ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if path.hasPrefix("~") { path = (path as NSString).expandingTildeInPath }
        for base in [root.path, resolvedRoot.path] where path == base || path.hasPrefix(base + "/") {
            path = String(path.dropFirst(base.count))
            break
        }
        if path.hasPrefix("/") {
            let first = path.split(separator: "/").first.map(String.init) ?? ""
            if ["Users", "System", "Library", "private", "Volumes", "Applications", "opt", "usr", "var", "tmp", "etc"].contains(first) {
                throw ToolError("'\(input ?? "")' is outside iCloud Drive. Use a path relative to the iCloud Drive root, e.g. 'Documents/file.txt'.")
            }
        }
        for prefix in ["iCloud Drive/", "iCloud Drive"] where path.hasPrefix(prefix) {
            path = String(path.dropFirst(prefix.count))
            break
        }
        let parts = path.split(separator: "/").map(String.init).filter { !$0.isEmpty && $0 != "." }
        if parts.contains("..") { throw ToolError("'..' is not allowed in paths.") }

        var url = root
        for part in parts { url.appendPathComponent(part) }

        let check = fm.fileExists(atPath: url.path)
            ? url.resolvingSymlinksInPath()
            : url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent)
        let rootPath = resolvedRoot.path
        guard check.path == rootPath || check.path.hasPrefix(rootPath + "/") else {
            throw ToolError("'\(input ?? "")' leads outside iCloud Drive.")
        }
        if mustExist && !fm.fileExists(atPath: url.path) {
            throw ToolError("Nothing at '\(relative(url))' in iCloud Drive. Use drive_list or drive_search to find it.")
        }
        return url
    }

    func relative(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        guard path.count > root.path.count, path.hasPrefix(root.path + "/") else { return "" }
        return String(path.dropFirst(root.path.count + 1))
    }

    private func isRoot(_ url: URL) -> Bool { url.standardizedFileURL.path == root.path }

    // MARK: - Metadata

    static let keys: [URLResourceKey] = [
        .isDirectoryKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey, .contentTypeKey,
        .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey,
        .ubiquitousItemIsUploadedKey, .ubiquitousItemIsUploadingKey, .ubiquitousItemHasUnresolvedConflictsKey,
        .ubiquitousItemIsSharedKey, .ubiquitousItemDownloadingErrorKey, .ubiquitousItemUploadingErrorKey,
    ]

    private func values(_ url: URL) -> URLResourceValues? {
        try? url.resourceValues(forKeys: Set(Self.keys))
    }

    private func isFolder(_ url: URL) -> Bool {
        let v = values(url)
        return v?.isDirectory == true && v?.isPackage != true
    }

    static func downloadState(_ v: URLResourceValues?) -> String? {
        guard let v, v.isUbiquitousItem == true else { return nil }
        if v.ubiquitousItemIsDownloading == true { return "downloading" }
        switch v.ubiquitousItemDownloadingStatus {
        case .some(.current), .some(.downloaded): return "local"
        case .some(.notDownloaded): return "cloud-only"
        default: return nil
        }
    }

    func entry(_ url: URL, detailed: Bool = false) -> [String: Any] {
        let v = values(url)
        let type = v?.isPackage == true ? "package" : (v?.isDirectory == true ? "folder" : "file")
        var fields: [String: Any?] = [
            "name": url.lastPathComponent,
            "path": relative(url),
            "type": type,
            "size": type == "folder" ? nil : v?.fileSize,
            "modified": v?.contentModificationDate.map(DateUtil.iso),
            "download": Self.downloadState(v),
        ]
        if v?.ubiquitousItemIsUploaded == false && v?.isUbiquitousItem == true {
            fields["upload"] = v?.ubiquitousItemIsUploading == true ? "uploading" : "waiting"
        }
        if v?.ubiquitousItemHasUnresolvedConflicts == true { fields["conflicts"] = true }
        if v?.ubiquitousItemIsShared == true { fields["shared"] = true }
        if detailed {
            fields["created"] = v?.creationDate.map(DateUtil.iso)
            fields["content_type"] = v?.contentType?.preferredMIMEType ?? v?.contentType?.identifier
            fields["kind"] = v?.contentType?.localizedDescription
            fields["in_icloud"] = v?.isUbiquitousItem ?? false
            fields["download_error"] = v?.ubiquitousItemDownloadingError?.localizedDescription
            fields["upload_error"] = v?.ubiquitousItemUploadingError?.localizedDescription
            if type == "folder" {
                fields["items"] = (try? fm.contentsOfDirectory(atPath: url.path))?.filter { !$0.hasPrefix(".") }.count
            }
        }
        return fields.compactMapValues { $0 }
    }

    // MARK: - Read tools

    func list(_ args: Args) throws -> [String: Any] {
        let base = try resolve(args.string("path"))
        guard isFolder(base) else {
            throw ToolError("'\(relative(base))' is a file. Use drive_info or drive_read.")
        }
        let depth = min(max(args.int("depth") ?? 1, 1), 5)
        let limit = min(max(args.int("limit") ?? 200, 1), 2000)
        let options: FileManager.DirectoryEnumerationOptions = args.bool("include_hidden") == true ? [] : [.skipsHiddenFiles]

        var entries: [[String: Any]] = []
        var queue: [(URL, Int)] = [(base, 1)]
        var truncated = false
        outer: while !queue.isEmpty {
            let (folder, level) = queue.removeFirst()
            let children: [URL]
            do {
                children = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: Self.keys, options: options)
            } catch {
                throw Self.friendly(error, path: relative(folder))
            }
            for child in children.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
                if entries.count >= limit {
                    truncated = true
                    break outer
                }
                entries.append(entry(child))
                if level < depth && isFolder(child) { queue.append((child, level + 1)) }
            }
        }
        return ["path": relative(base), "count": entries.count, "truncated": truncated, "entries": entries]
    }

    func search(_ args: Args) throws -> [String: Any] {
        let base = try resolve(args.string("path"))
        let query = nonEmpty(args.string("query"))
        let content = nonEmpty(args.string("content"))
        let extensions = Set((args.stringArray("extensions") ?? []).map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) }.filter { !$0.isEmpty })
        let kind = (args.string("type") ?? "any").lowercased()
        let after = try DateUtil.rangeStart(args.string("modified_after"), field: "modified_after")
        let before = try DateUtil.rangeEnd(args.string("modified_before"), field: "modified_before")
        guard query != nil || content != nil || !extensions.isEmpty || after != nil || before != nil else {
            throw ToolError("Give at least one of query, content, extensions, modified_after or modified_before.")
        }
        guard ["file", "folder", "any"].contains(kind) else { throw ToolError("'type' must be file, folder or any") }
        let limit = min(max(args.int("limit") ?? 50, 1), 500)
        let filter = SearchFilter(query: query?.lowercased(), extensions: extensions, kind: kind, after: after, before: before)

        guard var matches = spotlight(base: base, filter: filter, content: content) else {
            throw ToolError("Spotlight didn't answer the search. Check bridge_status; on the Mac, Spotlight must be indexing iCloud Drive.")
        }
        var result: [String: Any] = [:]
        matches.sort { $0.1 > $1.1 }
        result["count"] = min(matches.count, limit)
        result["total_matches"] = matches.count
        result["truncated"] = matches.count > limit
        result["results"] = matches.prefix(limit).map { entry($0.0) }
        return result
    }

    struct SearchFilter {
        var query: String?
        var extensions: Set<String>
        var kind: String
        var after: Date?
        var before: Date?
    }

    /// Checks a candidate against every filter (Spotlight results are re-checked too).
    private func accepts(_ url: URL, _ filter: SearchFilter) -> Date? {
        if let query = filter.query, !url.lastPathComponent.lowercased().contains(query) { return nil }
        if !filter.extensions.isEmpty && !filter.extensions.contains(url.pathExtension.lowercased()) { return nil }
        let v = values(url)
        let folder = v?.isDirectory == true && v?.isPackage != true
        if filter.kind == "file" && folder || filter.kind == "folder" && !folder { return nil }
        let modified = v?.contentModificationDate ?? .distantPast
        if let after = filter.after, modified < after { return nil }
        if let before = filter.before, modified > before { return nil }
        return modified
    }

    /// Spotlight (the index Finder uses for iCloud Drive, cloud-only files
    /// included). nil if Spotlight can't run the query.
    private func spotlight(base: URL, filter: SearchFilter, content: String?) -> [(URL, Date)]? {
        let quoted = Spotlight.quoted
        let iso = ISO8601DateFormatter()
        var clauses: [String] = []
        if let query = filter.query { clauses.append("kMDItemFSName == \"*\(quoted(query))*\"cd") }
        if let content { clauses.append("kMDItemTextContent == \"*\(quoted(content))*\"cd") }
        if !filter.extensions.isEmpty {
            clauses.append("(" + filter.extensions.sorted().map { "kMDItemFSName == \"*.\(quoted($0))\"c" }.joined(separator: " || ") + ")")
        }
        if filter.kind == "folder" { clauses.append("kMDItemContentType == \"public.folder\"") }
        if let after = filter.after { clauses.append("kMDItemFSContentChangeDate >= $time.iso(\(iso.string(from: after)))") }
        if let before = filter.before { clauses.append("kMDItemFSContentChangeDate <= $time.iso(\(iso.string(from: before)))") }

        guard let paths = Spotlight.paths(matching: clauses.joined(separator: " && "), in: base, max: 10_000) else { return nil }
        var found: [(URL, Date)] = []
        for path in paths {
            let url = URL(fileURLWithPath: path)
            // Stay inside the root, skip hidden items and items inside packages.
            let rel = relative(url)
            guard !rel.isEmpty, !rel.split(separator: "/").contains(where: { $0.hasPrefix(".") }) else { continue }
            if url.deletingLastPathComponent().pathComponents.contains(where: { ["pages", "numbers", "key", "app", "rtfd", "bundle", "photoslibrary"].contains(($0 as NSString).pathExtension.lowercased()) }) { continue }
            if let modified = accepts(url, filter) { found.append((url, modified)) }
        }
        return found
    }

    func info(_ args: Args) throws -> [String: Any] {
        entry(try resolve(try args.requiredString("path")), detailed: true)
    }

    func read(_ args: Args) async throws -> [String: Any] {
        let url = try resolve(try args.requiredString("path"))
        let v = values(url)
        if v?.isDirectory == true {
            throw ToolError(v?.isPackage == true
                ? "'\(relative(url))' is a package (e.g. a Pages, Numbers or Keynote document), which can't be read as a file."
                : "'\(relative(url))' is a folder. Use drive_list.")
        }
        let mode = (args.string("as") ?? "auto").lowercased()
        guard ["auto", "text", "base64"].contains(mode) else { throw ToolError("'as' must be auto, text or base64") }
        let offset = max(args.int("offset") ?? 0, 0)
        let maxBytes = min(max(args.int("max_bytes") ?? 200_000, 1), 3_000_000)

        try await ensureLocal(url, timeout: 120)
        let type = v?.contentType ?? UTType(filenameExtension: url.pathExtension)
        var result: [String: Any] = ["path": relative(url), "size": v?.fileSize ?? 0]
        if let mime = type?.preferredMIMEType { result["content_type"] = mime }

        if mode == "base64" {
            let (data, total) = try readBytes(url, offset: offset, count: maxBytes)
            result["encoding"] = "base64"
            result["data"] = data.base64EncodedString()
            return paged(result, offset: offset, returned: data.count, total: total)
        }

        if mode == "auto", let type {
            if type.conforms(to: .pdf) {
                guard let document = PDFDocument(url: url) else { throw ToolError("Couldn't open the PDF.") }
                result["format"] = "pdf-text"
                result["pages"] = document.pageCount
                return textSlice(document.string ?? "", into: result, offset: offset, max: maxBytes)
            }
            if [UTType.rtf, .rtfd, .flatRTFD].contains(where: type.conforms(to:)) || ["docx", "doc", "odt"].contains(url.pathExtension.lowercased()) {
                let text = try NSAttributedString(url: url, options: [:], documentAttributes: nil).string
                result["format"] = "document-text"
                return textSlice(text, into: result, offset: offset, max: maxBytes)
            }
            if type.conforms(to: .image) {
                return try image(url, into: result)
            }
        }

        let (data, total) = try readBytes(url, offset: offset, count: maxBytes)
        guard let text = Self.decodeText(data) else {
            throw ToolError("'\(relative(url))' isn't text (\(type?.localizedDescription ?? "unknown type")). Use as: 'base64' to get the raw bytes.")
        }
        result["format"] = "text"
        result["text"] = text
        return paged(result, offset: offset, returned: data.count, total: total)
    }

    func download(_ args: Args) async throws -> [String: Any] {
        let url = try resolve(try args.requiredString("path"))
        do { try fm.startDownloadingUbiquitousItem(at: url) } catch { throw Self.friendly(error, path: relative(url)) }
        if args.bool("wait") == true && !isFolder(url) {
            try await ensureLocal(url, timeout: 300)
        }
        return ["requested": true, "item": entry(url)]
    }

    // MARK: - Write tools

    func write(_ args: Args) throws -> [String: Any] {
        let url = try resolve(try args.requiredString("path"), mustExist: false)
        guard !isRoot(url) else { throw ToolError("Give a file path.") }
        guard let content = args.string("content") else { throw ToolError("'content' is required") }
        let data: Data
        switch (args.string("encoding") ?? "text").lowercased() {
        case "text": data = Data(content.utf8)
        case "base64":
            guard let decoded = Data(base64Encoded: content, options: .ignoreUnknownCharacters) else {
                throw ToolError("'content' isn't valid base64")
            }
            data = decoded
        default: throw ToolError("'encoding' must be text or base64")
        }
        let exists = fm.fileExists(atPath: url.path)
        if exists {
            if values(url)?.isDirectory == true { throw ToolError("'\(relative(url))' is a folder.") }
            guard args.bool("overwrite") == true else {
                throw ToolError("'\(relative(url))' already exists. Pass overwrite: true to replace it.")
            }
        }
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try coordinate(writing: url, options: exists ? .forReplacing : []) { target in
            try data.write(to: target, options: .atomic)
        }
        return ["written": true, "replaced": exists, "bytes": data.count, "file": entry(url)]
    }

    func createFolder(_ args: Args) throws -> [String: Any] {
        let url = try resolve(try args.requiredString("path"), mustExist: false)
        if fm.fileExists(atPath: url.path) {
            guard isFolder(url) else { throw ToolError("'\(relative(url))' exists and isn't a folder.") }
            return ["created": false, "folder": entry(url)]
        }
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return ["created": true, "folder": entry(url)]
    }

    func move(_ args: Args) throws -> [String: Any] {
        let source = try resolve(try args.requiredString("from"))
        guard !isRoot(source) else { throw ToolError("Can't move the iCloud Drive root.") }
        var target = try resolve(try args.requiredString("to"), mustExist: false)
        if isFolder(target) { target.appendPathComponent(source.lastPathComponent) }
        guard target.standardizedFileURL != source.standardizedFileURL else { throw ToolError("'from' and 'to' are the same.") }
        if source.hasDirectoryPath || isFolder(source), target.path.hasPrefix(source.path + "/") {
            throw ToolError("Can't move a folder into itself.")
        }
        var replaced: String?
        if fm.fileExists(atPath: target.path) {
            guard args.bool("overwrite") == true else {
                throw ToolError("'\(relative(target))' already exists. Pass overwrite: true to replace it (the old one goes to Recently Deleted).")
            }
            replaced = relative(target)
            try trashItem(target)
        }
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinationError: NSError?
        var moveError: Error?
        coordinator.coordinate(writingItemAt: source, options: .forMoving, writingItemAt: target, options: .forReplacing,
                               error: &coordinationError) { from, to in
            do {
                try fm.moveItem(at: from, to: to)
                coordinator.item(at: from, didMoveTo: to)
            } catch {
                moveError = error
            }
        }
        if let error = coordinationError ?? moveError { throw Self.friendly(error, path: relative(source)) }
        var result: [String: Any] = ["moved": true, "from": relative(source), "item": entry(target)]
        if let replaced { result["trashed_existing"] = replaced }
        return result
    }

    func trash(_ args: Args) throws -> [String: Any] {
        let url = try resolve(try args.requiredString("path"))
        guard !isRoot(url) else { throw ToolError("Can't trash the iCloud Drive root.") }
        let summary = entry(url)
        try trashItem(url)
        return ["trashed": true, "item": summary, "note": "Recoverable from Recently Deleted in iCloud Drive (or the Trash) for 30 days."]
    }

    func evict(_ args: Args) throws -> [String: Any] {
        let url = try resolve(try args.requiredString("path"))
        guard values(url)?.isUbiquitousItem == true else { throw ToolError("'\(relative(url))' isn't stored in iCloud.") }
        do { try fm.evictUbiquitousItem(at: url) } catch { throw Self.friendly(error, path: relative(url)) }
        return ["evicted": true, "item": entry(url)]
    }

    private func trashItem(_ url: URL) throws {
        try coordinate(writing: url, options: .forDeleting) { target in
            try fm.trashItem(at: target, resultingItemURL: nil)
        }
    }

    // MARK: - Health

    func health(timeout: TimeInterval, useCache: Bool) async -> ModuleHealth {
        guard fm.fileExists(atPath: root.path) else {
            return ModuleHealth(state: .error, summary: "iCloud Drive isn't set up on this Mac", iCloudConnected: false,
                                details: ["No folder at \(root.path).", "Turn on iCloud Drive in System Settings > Apple Account > iCloud."])
        }
        let result = await probe.check(root: root, timeout: timeout, useCache: useCache)
        switch result {
        case .ok(let names, let ubiquitous):
            var details = ["\(names.count) items at the top level"]
            let desktopAndDocuments = names.contains("Desktop") && names.contains("Documents")
            details.append("Desktop & Documents in iCloud: \(desktopAndDocuments ? "on" : "off")")
            if !ubiquitous { details.append("Couldn't confirm the items are synced with iCloud.") }

            // Search depends on Spotlight; without it results would be silently incomplete.
            var state: ModuleHealth.State = ubiquitous ? .ok : .warning
            switch await spotlightCheck.check(root: root, useCache: useCache) {
            case .indexed(let note):
                details.append("Spotlight: indexing iCloud Drive (\(note))")
            case .unknown(let note):
                details.append("Spotlight: not confirmed yet (\(note))")
                state = .warning
            case .notIndexed(let reason, let fix):
                return ModuleHealth(state: .error, summary: "Spotlight isn't indexing iCloud Drive", permission: "allowed",
                                    iCloudConnected: ubiquitous, blocking: true,
                                    details: [reason] + fix + ["iCloud Drive turns back on by itself within a minute of Spotlight finding its files."])
            }
            return ModuleHealth(state: state,
                                summary: ubiquitous ? "Access OK · iCloud Drive connected" : "Access OK · sync not confirmed",
                                permission: "allowed", iCloudConnected: ubiquitous || names.isEmpty, details: details)
        case .denied:
            return ModuleHealth(state: .error, summary: "No permission to read iCloud Drive", permission: "denied",
                                details: ["Allow iCloud MCP Bridge in System Settings > Privacy & Security > Files & Folders, then restart the service."])
        case .pending:
            return ModuleHealth(state: .warning, summary: "Waiting for permission", permission: "not determined",
                                canRequestAccess: true, details: ["Check for a macOS prompt asking to allow access to iCloud Drive."])
        case .failed(let message):
            return ModuleHealth(state: .error, summary: "Can't read iCloud Drive", details: [message])
        }
    }

    // MARK: - Helpers

    /// Makes sure a cloud-only file is on disk. A coordinated read makes iCloud
    /// download it; the coordinator is cancelled if it takes too long.
    func ensureLocal(_ url: URL, timeout: TimeInterval) async throws {
        let v = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        guard v?.isUbiquitousItem == true, v?.ubiquitousItemDownloadingStatus == .notDownloaded else { return }
        try? fm.startDownloadingUbiquitousItem(at: url)
        let coordinator = NSFileCoordinator(filePresenter: nil)
        let once = Once()
        let relativePath = relative(url)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global().async {
                var error: NSError?
                coordinator.coordinate(readingItemAt: url, options: [], error: &error) { _ in }
                guard once.claim() else { return }
                if let error { continuation.resume(throwing: Self.friendly(error, path: relativePath)) } else { continuation.resume() }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                guard once.claim() else { return }
                coordinator.cancel()
                continuation.resume(throwing: ToolError("'\(relativePath)' is still downloading from iCloud after \(Int(timeout))s. Try again shortly."))
            }
        }
    }

    private func coordinate(writing url: URL, options: NSFileCoordinator.WritingOptions, _ body: (URL) throws -> Void) throws {
        var coordinationError: NSError?
        var bodyError: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: options, error: &coordinationError) { target in
            do { try body(target) } catch { bodyError = error }
        }
        if let error = coordinationError ?? bodyError { throw Self.friendly(error, path: relative(url)) }
    }

    private func readBytes(_ url: URL, offset: Int, count: Int) throws -> (Data, Int) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let total = Int(try handle.seekToEnd())
        try handle.seek(toOffset: UInt64(min(offset, total)))
        return (try handle.read(upToCount: count) ?? Data(), total)
    }

    private func paged(_ base: [String: Any], offset: Int, returned: Int, total: Int) -> [String: Any] {
        var result = base
        let end = offset + returned
        result["offset"] = offset
        result["truncated"] = end < total
        if end < total { result["next_offset"] = end }
        return result
    }

    private func textSlice(_ text: String, into base: [String: Any], offset: Int, max: Int) -> [String: Any] {
        var result = base
        let characters = Array(text)
        let start = min(offset, characters.count)
        let end = min(start + max, characters.count)
        result["text"] = String(characters[start..<end])
        result["offset"] = start
        result["total_characters"] = characters.count
        result["truncated"] = end < characters.count
        if end < characters.count { result["next_offset"] = end }
        return result
    }

    /// UTF-8 text, tolerating a multi-byte character cut off at the end. nil for binary data.
    static func decodeText(_ data: Data) -> String? {
        if data.prefix(8192).contains(0) { return nil }
        for trim in 0...3 where data.count >= trim {
            if let text = String(data: data.dropLast(trim), encoding: .utf8) { return text }
        }
        return nil
    }

    /// Images go back as a JPEG no larger than 1568 px, which Claude can view (HEIC included).
    private func image(_ url: URL, into base: [String: Any]) throws -> [String: Any] {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw ToolError("Couldn't open the image.") }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1568,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw ToolError("Couldn't decode the image.")
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw ToolError("Couldn't encode the image.")
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ToolError("Couldn't encode the image.") }

        var result = base
        result["format"] = "image"
        result["width"] = image.width
        result["height"] = image.height
        if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            result["original_width"] = properties[kCGImagePropertyPixelWidth]
            result["original_height"] = properties[kCGImagePropertyPixelHeight]
        }
        result[MCPContent.key] = [MCPContent.image(base64: (output as Data).base64EncodedString(), mimeType: "image/jpeg")]
        return result
    }

    static func friendly(_ error: Error, path: String) -> Error {
        if error is ToolError { return error }
        let ns = error as NSError
        let permission = (ns.domain == NSCocoaErrorDomain && [NSFileReadNoPermissionError, NSFileWriteNoPermissionError].contains(ns.code))
            || (ns.domain == NSPOSIXErrorDomain && [Int(EPERM), Int(EACCES)].contains(ns.code))
            || ((ns.userInfo[NSUnderlyingErrorKey] as? NSError).map { $0.domain == NSPOSIXErrorDomain && [Int(EPERM), Int(EACCES)].contains($0.code) } ?? false)
        if permission {
            return ToolError("macOS denied access to '\(path)'. Allow iCloud MCP Bridge in System Settings > Privacy & Security > Files & Folders.")
        }
        return ToolError("'\(path)': \(ns.localizedDescription)")
    }
}

/// Resumes a continuation at most once (download vs. timeout).
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

/// Checks that the agent may read the root, off-thread with a timeout: while
/// a macOS permission prompt is up, file access blocks until it's answered.
actor AccessProbe {
    enum Result {
        case ok(names: [String], ubiquitous: Bool)
        case denied
        case pending
        case failed(String)
    }

    private var cached: (Result, Date)?
    private var inFlight: Task<Result, Never>?

    func check(root: URL, timeout: TimeInterval, useCache: Bool) async -> Result {
        if useCache, let (result, at) = cached {
            let ttl: TimeInterval = if case .ok = result { 30 } else { 5 }
            if Date().timeIntervalSince(at) < ttl { return result }
        }
        let task = inFlight ?? Task.detached { Self.readRoot(root) }
        inFlight = task
        let result = await withTaskGroup(of: Result?.self) { group in
            group.addTask { await task.value }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeout))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? .pending
        }
        if case .pending = result {} else { inFlight = nil }
        cached = (result, Date())
        return result
    }

    private static func readRoot(_ root: URL) -> Result {
        do {
            let children = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isUbiquitousItemKey],
                                                                       options: [.skipsHiddenFiles])
            let ubiquitous = children.prefix(20).contains {
                (try? $0.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem) == true
            }
            return .ok(names: children.map(\.lastPathComponent), ubiquitous: ubiquitous)
        } catch {
            if case let tool as ToolError = DriveStore.friendly(error, path: ""), tool.description.hasPrefix("macOS denied") {
                return .denied
            }
            return .failed(error.localizedDescription)
        }
    }
}

/// Spotlight queries through the public MDQuery API (synchronous, no run loop needed).
enum Spotlight {
    /// Escapes text for a quoted Spotlight query value.
    static func quoted(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "*", with: "\\*")
    }

    /// Paths matching `query` under `scope`, or nil if Spotlight can't run it.
    static func paths(matching query: String, in scope: URL, max: Int) -> [String]? {
        guard let mdQuery = MDQueryCreate(kCFAllocatorDefault, query as CFString, nil, nil) else { return nil }
        MDQuerySetSearchScope(mdQuery, [scope.path] as CFArray, 0)
        MDQuerySetMaxCount(mdQuery, max)
        guard MDQueryExecute(mdQuery, CFOptionFlags(kMDQuerySynchronous.rawValue)) else { return nil }
        var paths: [String] = []
        for index in 0..<MDQueryGetResultCount(mdQuery) {
            guard let raw = MDQueryGetResultAtIndex(mdQuery, index) else { continue }
            let item = Unmanaged<MDItem>.fromOpaque(raw).takeUnretainedValue()
            if let path = MDItemCopyAttribute(item, kMDItemPath) as? String { paths.append(path) }
        }
        return paths
    }
}

/// Confirms Spotlight is indexing the root: picks a few existing items and
/// checks Spotlight returns them. Catches indexing turned off, iCloud Drive
/// excluded in Spotlight's privacy list, or a broken index. When nothing is
/// found, `mdutil -s` on the volume tells which.
actor SpotlightCheck {
    enum Result {
        case indexed(String)
        case notIndexed(reason: String, fix: [String])
        case unknown(String)
    }

    private var cached: (Result, Date)?

    func check(root: URL, useCache: Bool) async -> Result {
        if useCache, let (result, at) = cached {
            let ttl: TimeInterval = if case .indexed = result { 300 } else { 60 }
            if Date().timeIntervalSince(at) < ttl { return result }
        }
        let result = await Task.detached { Self.run(root) }.value
        cached = (result, Date())
        return result
    }

    static func run(_ root: URL) -> Result {
        let samples = pickSamples(root)
        guard !samples.isEmpty else { return .unknown("no items older than 15 minutes to check") }
        for (index, sample) in samples.enumerated() where found(sample) {
            return .indexed("found \(index + 1) of \(samples.count) items checked")
        }

        let volume = (try? root.resourceValues(forKeys: [.volumeURLKey]))?.volume ?? URL(fileURLWithPath: "/")
        let status = mdutilStatus(volume)
        let lower = status.lowercased()
        let checked = "Spotlight returned none of \(samples.count) existing iCloud Drive items."
        if lower.contains("disabled") {
            return .notIndexed(
                reason: "Spotlight indexing is turned off for \(volume.path) (mdutil: \(status)). \(checked)",
                fix: ["Turn it on in Terminal: sudo mdutil -i on \(volume.path)",
                      "Then wait for indexing to finish; a Finder search shows progress."])
        }
        return .notIndexed(
            reason: "\(checked) " + (lower.contains("enabled")
                ? "Indexing is on for \(volume.path), so iCloud Drive (or a folder that contains it) is probably excluded, or the index is still building or damaged."
                : "mdutil reports: \(status)."),
            fix: ["Open System Settings > Spotlight > Search Privacy and remove iCloud Drive, your Library or your home folder if listed.",
                  "If nothing is excluded and indexing has had time to finish, rebuild the index in Terminal: sudo mdutil -E \(volume.path)"])
    }

    /// Up to 8 items at the top level and one level down, unchanged for 15
    /// minutes (newer ones may not be indexed yet).
    private static func pickSamples(_ root: URL) -> [URL] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isDirectoryKey, .isPackageKey]
        let cutoff = Date().addingTimeInterval(-15 * 60)
        func children(_ url: URL) -> [URL] {
            ((try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? [])
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        func settled(_ url: URL) -> Bool {
            ((try? url.resourceValues(forKeys: Set(keys)))?.contentModificationDate ?? .distantFuture) < cutoff
        }
        let top = children(root)
        var picks = Array(top.filter(settled).prefix(4))
        for folder in top where (try? folder.resourceValues(forKeys: Set(keys)))?.isDirectory == true
            && (try? folder.resourceValues(forKeys: Set(keys)))?.isPackage != true {
            picks += children(folder).filter(settled).prefix(2)
            if picks.count >= 8 { break }
        }
        return Array(picks.prefix(8))
    }

    private static func found(_ url: URL) -> Bool {
        let query = "kMDItemFSName == \"\(Spotlight.quoted(url.lastPathComponent))\""
        let target = url.standardizedFileURL.path
        return Spotlight.paths(matching: query, in: url.deletingLastPathComponent(), max: 50)?
            .contains { path in
                path == target || "/System/Volumes/Data" + target == path || path.replacingOccurrences(of: "/System/Volumes/Data", with: "") == target
            } ?? false
    }

    private static func mdutilStatus(_ volume: URL) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/mdutil")
        process.arguments = ["-s", volume.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            return lines.last(where: { !$0.isEmpty && !$0.hasSuffix(":") }) ?? "unknown"
        } catch {
            return "unknown (\(error.localizedDescription))"
        }
    }
}

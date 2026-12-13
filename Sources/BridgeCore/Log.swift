import Foundation

/// Line log to ~/Library/Logs/icloud-mcp-bridge.log (and stderr). The agent
/// writes the file itself because a plist bundled for SMAppService can't use
/// "~" in StandardErrorPath.
public enum Log {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handle: FileHandle?
    private static let maxBytes: UInt64 = 5 * 1024 * 1024

    public static func configure(file: URL) {
        lock.lock()
        defer { lock.unlock() }
        let fm = FileManager.default
        try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let size = (try? fm.attributesOfItem(atPath: file.path))?[.size] as? UInt64, size > maxBytes {
            let old = file.appendingPathExtension("1")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: file, to: old)
        }
        if !fm.fileExists(atPath: file.path) { fm.createFile(atPath: file.path, contents: nil) }
        handle = try? FileHandle(forWritingTo: file)
        _ = try? handle?.seekToEnd()
    }

    public static func write(_ message: String) {
        let timestamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withInternetDateTime])
        let line = Data("[\(timestamp)] \(message)\n".utf8)
        lock.lock()
        defer { lock.unlock() }
        handle?.write(line)
        FileHandle.standardError.write(line)
    }
}

public func log(_ message: String) { Log.write(message) }

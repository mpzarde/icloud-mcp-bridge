import Foundation

/// Dates in and out. Input accepts ISO 8601 with an offset, a local
/// date-time (interpreted in the Mac's time zone) or a bare date.
/// Output is ISO 8601 in the Mac's local time zone with its offset.
public enum DateUtil {
    public struct Parsed {
        public let date: Date
        public let dateOnly: Bool
    }

    private static func posix(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone.autoupdatingCurrent
        formatter.dateFormat = format
        return formatter
    }

    private static let dayFormatter = posix("yyyy-MM-dd")

    private static let localFormatters = [
        "yyyy-MM-dd'T'HH:mm:ss",
        "yyyy-MM-dd'T'HH:mm",
        "yyyy-MM-dd HH:mm:ss",
        "yyyy-MM-dd HH:mm",
    ].map(posix)

    private static let isoInputs: [ISO8601DateFormatter] = {
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return [plain, fractional]
    }()

    private static let isoOutput: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone.autoupdatingCurrent
        return formatter
    }()

    public static func iso(_ date: Date) -> String { isoOutput.string(from: date) }

    public static func dateOnly(_ date: Date) -> String { dayFormatter.string(from: date) }

    public static func parse(_ text: String, field: String) throws -> Parsed {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.count == 10, let date = dayFormatter.date(from: trimmed) {
            return Parsed(date: date, dateOnly: true)
        }
        for formatter in isoInputs {
            if let date = formatter.date(from: trimmed) { return Parsed(date: date, dateOnly: false) }
        }
        for formatter in localFormatters {
            if let date = formatter.date(from: trimmed) { return Parsed(date: date, dateOnly: false) }
        }
        throw ToolError("'\(field)': could not parse '\(text)'. Use ISO 8601, e.g. 2026-12-11T14:30:00-05:00, 2026-12-11T14:30 (Mac local time) or 2026-12-11.")
    }

    /// Start of a range: a bare date means the start of that day.
    public static func rangeStart(_ text: String?, field: String) throws -> Date? {
        guard let text = nonEmpty(text) else { return nil }
        return try parse(text, field: field).date
    }

    /// End of a range: a bare date means the end of that day (inclusive).
    public static func rangeEnd(_ text: String?, field: String) throws -> Date? {
        guard let text = nonEmpty(text) else { return nil }
        let parsed = try parse(text, field: field)
        return parsed.dateOnly ? endOfDay(parsed.date) : parsed.date
    }

    public static func endOfDay(_ date: Date) -> Date {
        let start = Calendar.current.startOfDay(for: date)
        return Calendar.current.date(byAdding: DateComponents(day: 1, second: -1), to: start) ?? date
    }
}

import Foundation

public struct ToolError: Error, CustomStringConvertible, LocalizedError {
    public let description: String
    public var errorDescription: String? { description }
    public init(_ description: String) { self.description = description }
}

/// Typed access to a tool call's `arguments` object (decoded by JSONSerialization).
public struct Args {
    public let raw: [String: Any]

    public init(_ raw: [String: Any]) { self.raw = raw }

    public func has(_ key: String) -> Bool { raw.keys.contains(key) }

    public func string(_ key: String) -> String? { raw[key] as? String }

    public func requiredString(_ key: String) throws -> String {
        guard let value = string(key), !value.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw ToolError("'\(key)' is required")
        }
        return value
    }

    public func bool(_ key: String) -> Bool? {
        if let value = raw[key] as? Bool { return value }
        if let value = raw[key] as? String { return ["true", "yes", "1"].contains(value.lowercased()) }
        return nil
    }

    public func int(_ key: String) -> Int? {
        if let value = raw[key] as? NSNumber { return value.intValue }
        if let value = raw[key] as? String { return Int(value) }
        return nil
    }

    public func stringArray(_ key: String) -> [String]? {
        if let values = raw[key] as? [Any] { return values.compactMap { $0 as? String } }
        if let value = raw[key] as? String, !value.isEmpty { return [value] }
        return nil
    }

    public func intArray(_ key: String) -> [Int]? {
        if let values = raw[key] as? [Any] { return values.compactMap { ($0 as? NSNumber)?.intValue } }
        if let value = raw[key] as? NSNumber { return [value.intValue] }
        return nil
    }
}

public func nonEmpty(_ text: String?) -> String? {
    guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    return text
}

public func jsonData(_ object: Any) -> Data {
    guard JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    else {
        return Data(#"{"error":"internal: response was not serializable"}"#.utf8)
    }
    return data
}

public func jsonString(_ object: Any) -> String {
    String(data: jsonData(object), encoding: .utf8) ?? "{}"
}

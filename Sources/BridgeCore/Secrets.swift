import Foundation
import Security

/// Module secrets (e.g. the Mail app-specific password) in the login keychain.
///
/// Only the agent reads and writes them: the app hands a new value to the agent
/// over the control API (POST /secrets/<module>/<name>). The agent creates the
/// item, so the item's access list names the agent and it can read it without
/// a keychain prompt, which matters on a headless Mac. With a real signing
/// certificate the access survives rebuilds; signed ad-hoc it doesn't.
public enum Secrets {
    public static let service = "local.icloudmcpbridge"

    private static func account(_ module: String, _ name: String) -> String { "\(module).\(name)" }

    public static func get(module: String, name: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account(module, name),
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func has(module: String, name: String) -> Bool { get(module: module, name: name) != nil }

    /// Stores `value`, or deletes the secret when it's nil or empty.
    public static func set(_ value: String?, module: String, name: String) throws {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account(module, name),
        ]
        guard let value, !value.isEmpty else {
            let status = SecItemDelete(base as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw error(status) }
            return
        }
        let data = Data(value.utf8)
        let status = SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = base
            add[kSecValueData as String] = data
            add[kSecAttrLabel as String] = "\(BridgeInfo.name) (\(module) \(name))"
            let addStatus = SecItemAdd(add as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw error(addStatus) }
        } else if status != errSecSuccess {
            throw error(status)
        }
    }

    private static func error(_ status: OSStatus) -> ToolError {
        let message = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
        return ToolError("Keychain: \(message)")
    }
}

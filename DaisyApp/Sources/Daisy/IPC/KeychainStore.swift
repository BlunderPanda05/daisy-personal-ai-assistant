import Foundation
import Security

/// Stores API keys safely in an owner-only (0600) local store so ad-hoc rebuilds never freeze on macOS Keychain ACL prompts,
/// while supporting explicit one-click import from legacy macOS Keychain when requested.
enum KeychainStore {
    private static let service = "com.vormir.daisy.apikeys"

    private static var credentialsFileURL: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Daisy", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("credentials.json")
    }

    static func save(key: String, value: String) -> Bool {
        var dict = loadAllLocal()
        if value.isEmpty {
            dict.removeValue(forKey: key)
        } else {
            dict[key] = value
        }
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted]) else {
            return false
        }
        do {
            try data.write(to: credentialsFileURL, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: credentialsFileURL.path)
            return true
        } catch {
            return false
        }
    }

    static func load(key: String) -> String? {
        let dict = loadAllLocal()
        return dict[key]
    }

    /// Explicit user-triggered import from macOS Keychain (never called automatically on launch so ad-hoc builds never block).
    static func importFromSystemKeychain(key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let val = String(data: data, encoding: .utf8),
              !val.isEmpty else {
            return nil
        }
        _ = save(key: key, value: val)
        return val
    }

    @discardableResult
    static func delete(key: String) -> Bool {
        save(key: key, value: "")
    }

    private static func loadAllLocal() -> [String: String] {
        guard let data = try? Data(contentsOf: credentialsFileURL),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return [:]
        }
        return dict
    }
}

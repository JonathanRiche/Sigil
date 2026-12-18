import Foundation
import Security

/// The imported SSH private key, kept in the Keychain (this device only, after first unlock).
/// Android encrypts its copy with Android Keystore; this is the iOS equivalent.
enum ImportedKey {
    private static let service = "dev.omarchy.sigil.imported-key"
    private static let account = "default"
    private static var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
    }
    static var exists: Bool {
        var q = query; q[kSecReturnAttributes] = true
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
    }
    /// Accepts at most 64 KiB of UTF-8 key text.
    static func save(_ data: Data) throws {
        guard !data.isEmpty, data.count <= 65536, String(data: data, encoding: .utf8) != nil else { throw VideoError("Key import failed (UTF-8 text, maximum 64 KiB)") }
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData] = data
        item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw VideoError("Keychain refused the key (\(status))") }
    }
    static func read() -> String? {
        var q = query; q[kSecReturnData] = true; q[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    static func delete() { SecItemDelete(query as CFDictionary) }
}

/// Saved connection settings, host pins and recents (Android SharedPreferences "connection",
/// "host_trust" and "controls").
enum Prefs {
    private static let d = UserDefaults.standard
    static var host: String { get { d.string(forKey: "host") ?? "" } set { d.set(newValue, forKey: "host") } }
    static var user: String { get { d.string(forKey: "user") ?? "" } set { d.set(newValue, forKey: "user") } }
    static var port: String { get { d.string(forKey: "port") ?? "22" } set { d.set(newValue, forKey: "port") } }
    static var useImportedKey: Bool { get { d.bool(forKey: "use_imported_key") } set { d.set(newValue, forKey: "use_imported_key") } }
    static var displayMode: DisplayMode { get { .parse(d.string(forKey: DisplayMode.preference)) } set { d.set(newValue.rawValue, forKey: DisplayMode.preference) } }
    static var streamQuality: StreamQuality { get { .parse(d.string(forKey: StreamQuality.preference)) } set { d.set(newValue.rawValue, forKey: StreamQuality.preference) } }
    static var desktopAudio: Bool { get { d.bool(forKey: "desktop_audio") } set { d.set(newValue, forKey: "desktop_audio") } }
    static var deckPinned: Bool { get { d.bool(forKey: "deck_pinned") } set { d.set(newValue, forKey: "deck_pinned") } }

    static func pin(host: String, port: Int) -> String {
        let value = (d.dictionary(forKey: "host_trust") as? [String: String])?[HostIdentity.key(host: host, port: port)] ?? ""
        return HostIdentity.validPin(value) ? value : ""
    }
    static func trust(host: String, port: Int, fingerprint: String) {
        var all = (d.dictionary(forKey: "host_trust") as? [String: String]) ?? [:]
        all[HostIdentity.key(host: host, port: port)] = fingerprint
        d.set(all, forKey: "host_trust")
    }

    struct Recent: Codable, Equatable { let user: String, host: String, port: Int, key: Bool }
    static var recents: [Recent] {
        get {
            guard let data = d.data(forKey: "recent"), let list = try? JSONDecoder().decode([Recent].self, from: data) else { return [] }
            return Array(list.filter { ConnectionDestination.parse("\($0.user)@\($0.host)") != nil && (1...65535).contains($0.port) }.prefix(12))
        }
        set { d.set(try? JSONEncoder().encode(Array(newValue.prefix(8))), forKey: "recent") }
    }
    static func remember(_ recent: Recent) {
        recents = [recent] + recents.filter { !($0.user == recent.user && $0.host == recent.host && $0.port == recent.port) }
    }
}

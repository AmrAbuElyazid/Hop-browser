import Foundation
import LocalAuthentication
import Security

/// A saved sign-in: the site it's for and the name it uses. The password
/// itself stays in the Keychain until it's asked for.
struct Credential: Identifiable, Hashable {
    var host: String
    var username: String
    var id: String { host + "\n" + username }
}

/// Hop's passwords, in the login Keychain: one generic password item per
/// site and name, readable only by Hop's signed app. Nothing is kept in
/// Hop's own files, and nothing leaves the Mac.
enum Passwords {
    /// Marks Hop's items, so listing them never touches another app's.
    /// Test runs keep theirs apart under separate names.
    /// Asked each time, not once: a test that touches the Keychain before
    /// saying it's a test must still never reach the real items.
    private static var kind: String { testing ? "Hop test password" : "Hop password" }
    private static var prefix: String { testing ? "hoptest:" : "hop:" }

    #if DEBUG
    /// Set by unit tests before they touch the Keychain at all.
    nonisolated(unsafe) static var forTests = false
    #endif

    /// Any run on a throwaway data folder (UI scripts, unit tests) works on
    /// test items only, never the real ones.
    private static var testing: Bool {
        #if DEBUG
        forTests || ProcessInfo.processInfo.environment["HOP_DATA_DIR"] != nil
            || ProcessInfo.processInfo.environment["HOP_SCRIPT"] != nil
        #else
        false
        #endif
    }

    private static func service(_ host: String) -> String { prefix + host.lowercased() }

    private static func base(_ host: String? = nil, _ username: String? = nil) -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrDescription as String: kind]
        if let host { query[kSecAttrService as String] = service(host) }
        if let username { query[kSecAttrAccount as String] = username }
        return query
    }

    /// Every saved sign-in, without their passwords.
    static func all() -> [Credential] { list(base()) }

    static func credentials(for host: String) -> [Credential] { list(base(host)) }

    private static func list(_ query: [String: Any]) -> [Credential] {
        var query = query
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        query[kSecReturnAttributes as String] = true
        var found: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess,
              let items = found as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            // A sign-in with no name is kept without an account.
            guard let service = item[kSecAttrService as String] as? String, service.hasPrefix(prefix) else { return nil }
            let account = item[kSecAttrAccount as String] as? String ?? ""
            return Credential(host: String(service.dropFirst(prefix.count)), username: account)
        }
        .sorted { ($0.host, $0.username) < ($1.host, $1.username) }
    }

    static func password(for credential: Credential) -> String? {
        var query = base(credential.host, credential.username)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        var found: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess,
              let data = found as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func save(_ password: String, for credential: Credential) -> Bool {
        let data = Data(password.utf8)
        let query = base(credential.host, credential.username)
        let update = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return true }
        guard update == errSecItemNotFound else { return false }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrLabel as String] = "Hop — \(credential.host)"
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func delete(_ credential: Credential) {
        SecItemDelete(base(credential.host, credential.username) as CFDictionary)
    }

    /// Asks for Touch ID or the Mac's password before a password is shown or copied.
    static func confirmOwner(reason: String) async -> Bool {
        let context = LAContext()
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    }
}

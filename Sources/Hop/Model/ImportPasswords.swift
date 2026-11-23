// Chromium's password recipe as Search reads it (https://github.com/driceroland/Search),
// Import.swift. Copyright (c) 2026 Office Commun. MIT License; see THIRD_PARTY_NOTICES.md.

import CommonCrypto
import Foundation
import Security
import SQLite3

/// A saved sign-in read from another browser.
struct ImportedLogin: Equatable, Sendable {
    var host: String
    var username: String
    var password: String
}

/// Dia's and Arc's saved passwords. Chromium keeps them in each profile's
/// "Login Data" file, each one encrypted with a key the browser keeps in
/// your Keychain ("Dia Safe Storage"); macOS asks you before giving Hop
/// that key, and the passwords go straight into Hop's Keychain items.
nonisolated enum ImportPasswords {
    /// How many are saved, without decrypting anything (no Keychain question).
    static func count(in source: ImportSource) -> Int {
        source.profiles.reduce(0) { total, profile in
            total + (query(source, profile, "SELECT COUNT(*) FROM logins WHERE blacklisted_by_user = 0 AND length(password_value) > 0") { statement in
                Int(sqlite3_column_int64(statement, 0))
            }.first ?? 0)
        }
    }

    /// The browser's key, ready to decrypt with: asks macOS, which asks
    /// you. Passwords and cookies share it, so it's asked for once.
    static func key(for source: ImportSource) -> [UInt8]? {
        passphrase(for: source).map(stretch)
    }

    /// Every saved web sign-in, decrypted, and how many couldn't be.
    static func read(_ source: ImportSource, key: [UInt8]?) -> (logins: [ImportedLogin], undecrypted: Int) {
        guard let key else { return ([], count(in: source)) }
        var logins: [ImportedLogin] = []
        var undecrypted = 0
        for profile in source.profiles {
            let rows = query(source, profile, "SELECT origin_url, username_value, password_value FROM logins WHERE blacklisted_by_user = 0 AND length(password_value) > 0") { statement -> (String, String, Data)? in
                guard let origin = sqlite3_column_text(statement, 0), let blob = sqlite3_column_blob(statement, 2) else { return nil }
                let user = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? ""
                return (String(cString: origin), user, Data(bytes: blob, count: Int(sqlite3_column_bytes(statement, 2))))
            }
            for case let (origin, user, blob)? in rows {
                guard let url = URL(string: origin), let scheme = url.scheme?.lowercased(),
                      scheme == "https" || scheme == "http", let host = url.host()?.lowercased() else { continue }
                guard let password = unwrap(blob, key: key) else { undecrypted += 1; continue }
                logins.append(ImportedLogin(host: host, username: user, password: password))
            }
        }
        return (logins, undecrypted)
    }

    /// The browser's own key, from the Keychain. Test runs keep a made-up one
    /// beside their made-up browser instead.
    private static func passphrase(for source: ImportSource) -> String? {
        if testing {
            return (try? String(contentsOf: source.root.appendingPathComponent("Safe Storage"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var found: CFTypeRef?
        let status = SecItemCopyMatching([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "\(source.rawValue) Safe Storage",
            kSecAttrAccount as String: source.rawValue,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ] as CFDictionary, &found)
        guard status == errSecSuccess, let data = found as? Data, let text = String(data: data, encoding: .utf8), !text.isEmpty
        else { return nil }
        return text
    }

    private static var testing: Bool {
        #if DEBUG
        ImportSource.testBase != nil || ProcessInfo.processInfo.environment["HOP_SCRIPT"] != nil
        #else
        false
        #endif
    }

    /// PBKDF2 over SHA-1, salt "saltysalt", 1003 rounds, 16 bytes: Chromium's recipe on the Mac.
    static func stretch(_ passphrase: String) -> [UInt8] {
        var key = [UInt8](repeating: 0, count: 16)
        let salt = Array("saltysalt".utf8)
        let pass = Array(passphrase.utf8)
        _ = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), passphrase, pass.count, salt, salt.count,
                                 CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003, &key, key.count)
        return key
    }

    /// "v10", then AES-128-CBC with an IV of sixteen spaces. Anything not
    /// encrypted that way isn't taken: a password in the clear in that file
    /// is one only some other program would have put there.
    static func unwrap(_ blob: Data, key: [UInt8]) -> String? {
        guard let plain = decrypt(blob, key: key) else { return nil }
        if let text = String(data: plain, encoding: .utf8) { return text }
        // Newer builds put a hash of the site in front; past it, the password.
        guard plain.count > 32 else { return nil }
        return String(data: plain.dropFirst(32), encoding: .utf8)
    }

    /// The bytes inside a "v10" blob.
    static func decrypt(_ blob: Data, key: [UInt8]) -> Data? {
        guard blob.count > 3, blob.prefix(3) == Data("v10".utf8) else { return nil }
        let body = [UInt8](blob.dropFirst(3))
        let iv = [UInt8](repeating: 0x20, count: 16)
        var out = [UInt8](repeating: 0, count: body.count + kCCBlockSizeAES128)
        var moved = 0
        guard CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES128), CCOptions(kCCOptionPKCS7Padding),
                      key, key.count, iv, body, body.count, &out, out.count, &moved) == kCCSuccess else { return nil }
        return Data(out.prefix(moved))
    }

    /// Runs a query on a copy of a profile's Login Data (the browser keeps its own locked).
    private static func query<T>(_ source: ImportSource, _ profile: String, _ sql: String, _ row: (OpaquePointer) -> T) -> [T] {
        let original = source.folder.appendingPathComponent("\(profile)/Login Data")
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("hop-logins-\(UUID().uuidString).sqlite")
        guard (try? FileManager.default.copyItem(at: original, to: copy)) != nil else { return [] }
        defer { try? FileManager.default.removeItem(at: copy) }
        var db: OpaquePointer?
        guard sqlite3_open_v2(copy.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { sqlite3_close(db); return [] }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return [] }
        defer { sqlite3_finalize(statement) }
        var rows: [T] = []
        while sqlite3_step(statement) == SQLITE_ROW { rows.append(row(statement)) }
        return rows
    }
}

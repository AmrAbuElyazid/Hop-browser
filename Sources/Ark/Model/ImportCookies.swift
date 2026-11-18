import CryptoKit
import Foundation
import SQLite3

/// A cookie read from another browser, as Chromium keeps it.
nonisolated struct ImportedCookie: Equatable, Sendable {
    /// ".example.com" for the site and everything under it; "example.com"
    /// for that host alone (Chromium's way, and Foundation's).
    var domain: String
    var name: String
    var value: String
    var path: String
    /// Nil: it lasts as long as the session.
    var expires: Date?
    var secure: Bool
    var httpOnly: Bool
    /// Chromium's numbers: -1 unspecified, 0 none, 1 lax, 2 strict.
    var sameSite: Int

    var httpCookie: HTTPCookie? {
        var properties: [HTTPCookiePropertyKey: Any] = [
            .domain: domain, .path: path.isEmpty ? "/" : path, .name: name, .value: value,
        ]
        if secure { properties[.secure] = "TRUE" }
        if let expires { properties[.expires] = expires }
        if httpOnly { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        switch sameSite {
        case 1: properties[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteLax.rawValue
        case 2: properties[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteStrict.rawValue
        default: break
        }
        return HTTPCookie(properties: properties)
    }
}

/// Dia's and Arc's cookies, which keep you signed in to sites. Chromium
/// keeps them in each profile's "Cookies" file, each value encrypted with
/// the same Keychain key as its passwords; they go into the matching Ark
/// profile's website data. Cookies tied to one embedding site
/// ("partitioned") and ones already expired are left behind.
nonisolated enum ImportCookies {
    /// How many there are to bring, without decrypting anything.
    static func count(in source: ImportSource) -> Int {
        let now = chromiumTime(.now)
        return source.profiles.reduce(0) { total, profile in
            total + (query(source, profile, "SELECT COUNT(*) FROM cookies WHERE \(unpartitioned(source, profile)) (has_expires = 0 OR expires_utc > \(now))") {
                Int(sqlite3_column_int64($0, 0))
            }.first ?? 0)
        }
    }

    /// Every cookie, decrypted, by profile folder, and how many couldn't be.
    static func read(_ source: ImportSource, key: [UInt8]?) -> (byProfile: [String: [ImportedCookie]], undecrypted: Int) {
        var byProfile: [String: [ImportedCookie]] = [:]
        var undecrypted = 0
        let now = Date.now
        for profile in source.profiles {
            // Newer Chromium puts a hash of the cookie's site before each value.
            let version = query(source, profile, "SELECT value FROM meta WHERE key = 'version'") { statement in
                sqlite3_column_text(statement, 0).flatMap { Int(String(cString: $0)) } ?? 0
            }.first ?? 0
            let sql = "SELECT host_key, name, value, encrypted_value, path, expires_utc, is_secure, is_httponly, samesite, has_expires FROM cookies WHERE \(unpartitioned(source, profile)) 1"
            let rows = query(source, profile, sql) { statement -> ImportedCookie? in
                guard let host = sqlite3_column_text(statement, 0), let name = sqlite3_column_text(statement, 1) else { return nil }
                let domain = String(cString: host)
                let lasts = sqlite3_column_int64(statement, 9) != 0
                let expires = lasts ? date(sqlite3_column_int64(statement, 5)) : nil
                if let expires, expires < now { return nil }
                var value = sqlite3_column_text(statement, 2).map { String(cString: $0) } ?? ""
                if value.isEmpty, let blob = sqlite3_column_blob(statement, 3) {
                    let sealed = Data(bytes: blob, count: Int(sqlite3_column_bytes(statement, 3)))
                    guard let key, var plain = ImportPasswords.decrypt(sealed, key: key) else { undecrypted += 1; return nil }
                    if version >= 24 {
                        // As Chromium does: a value without its site's hash isn't taken.
                        guard plain.count >= 32, plain.prefix(32) == Data(SHA256.hash(data: Data(domain.utf8))) else {
                            undecrypted += 1
                            return nil
                        }
                        plain = plain.dropFirst(32)
                    }
                    guard let text = String(data: plain, encoding: .utf8) else { undecrypted += 1; return nil }
                    value = text
                }
                return ImportedCookie(domain: domain, name: String(cString: name), value: value,
                                      path: sqlite3_column_text(statement, 4).map { String(cString: $0) } ?? "/",
                                      expires: expires, secure: sqlite3_column_int(statement, 6) != 0,
                                      httpOnly: sqlite3_column_int(statement, 7) != 0, sameSite: Int(sqlite3_column_int(statement, 8)))
            }
            let cookies = rows.compactMap { $0 }
            if !cookies.isEmpty { byProfile[profile] = cookies }
        }
        return (byProfile, undecrypted)
    }

    /// Partitioned cookies (CHIPS) have a top-frame site; older files have no such column.
    private static func unpartitioned(_ source: ImportSource, _ profile: String) -> String {
        let columns = query(source, profile, "SELECT name FROM pragma_table_info('cookies')") { statement in
            sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? ""
        }
        return columns.contains("top_frame_site_key") ? "top_frame_site_key = '' AND" : ""
    }

    /// Microseconds since 1601.
    private static func date(_ microseconds: Int64) -> Date? {
        guard microseconds > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(microseconds) / 1_000_000 - 11_644_473_600)
    }

    private static func chromiumTime(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 + 11_644_473_600) * 1_000_000)
    }

    /// Runs a query on a copy of a profile's Cookies file (the browser keeps its own locked).
    private static func query<T>(_ source: ImportSource, _ profile: String, _ sql: String, _ row: (OpaquePointer) -> T) -> [T] {
        let original = source.folder.appendingPathComponent("\(profile)/Cookies")
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("ark-cookies-\(UUID().uuidString).sqlite")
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

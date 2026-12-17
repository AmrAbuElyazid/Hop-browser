import CommonCrypto
import CryptoKit
import Foundation
import SQLite3
import Testing
@testable import Hop

extension AllTests {
    /// Reading a Chromium browser's saved passwords, from a made-up profile
    /// encrypted the way Chromium does it on the Mac.
    @MainActor @Suite(.serialized) struct PasswordImportTests {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("hop-pw-\(UUID().uuidString)")

        /// Before anything touches the Keychain: test items only, never the real ones.
        init() {
            Passwords.forTests = true
            _ = Scratch.folder
        }

        func v10(_ text: String, key: [UInt8]) -> Data {
            let plain = Array(text.utf8)
            let iv = [UInt8](repeating: 0x20, count: 16)
            var out = [UInt8](repeating: 0, count: plain.count + kCCBlockSizeAES128)
            var moved = 0
            _ = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES128), CCOptions(kCCOptionPKCS7Padding),
                        key, key.count, iv, plain, plain.count, &out, out.count, &moved)
            return Data("v10".utf8) + Data(out.prefix(moved))
        }

        /// A Dia with one profile, its key and its Login Data.
        func makeDia() throws {
            let profile = base.appendingPathComponent("Dia/User Data/Profile 2")
            try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
            try "test-passphrase".write(to: base.appendingPathComponent("Dia/Safe Storage"), atomically: true, encoding: .utf8)
            FileManager.default.createFile(atPath: profile.appendingPathComponent("History").path, contents: Data())
            let key = ImportPasswords.stretch("test-passphrase")
            var db: OpaquePointer?
            #expect(sqlite3_open(profile.appendingPathComponent("Login Data").path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            #expect(sqlite3_exec(db, "CREATE TABLE logins(origin_url TEXT, username_value TEXT, password_value BLOB, blacklisted_by_user INTEGER)", nil, nil, nil) == SQLITE_OK)
            let rows: [(String, String, Data, Int)] = [
                ("https://github.com/login", "me", v10("hunter2", key: key), 0),
                ("http://intranet.example/", "", v10("p@ss wörd", key: key), 0),
                ("android://abc@com.example/", "x", v10("nope", key: key), 0),      // not a web page
                ("https://never.example/", "x", v10("nope", key: key), 1),          // "never save here"
                ("https://plain.example/", "x", Data("cleartext".utf8), 0),         // not encrypted: refused
            ]
            for (origin, user, blob, never) in rows {
                var statement: OpaquePointer?
                #expect(sqlite3_prepare_v2(db, "INSERT INTO logins VALUES(?, ?, ?, ?)", -1, &statement, nil) == SQLITE_OK)
                sqlite3_bind_text(statement, 1, origin, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                sqlite3_bind_text(statement, 2, user, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                _ = blob.withUnsafeBytes { sqlite3_bind_blob(statement, 3, $0.baseAddress, Int32(blob.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
                sqlite3_bind_int(statement, 4, Int32(never))
                #expect(sqlite3_step(statement) == SQLITE_DONE)
                sqlite3_finalize(statement)
            }
        }

        @Test func readsAndDecrypts() throws {
            defer { try? FileManager.default.removeItem(at: base) }
            try makeDia()
            ImportSource.testBase = base
            defer { ImportSource.testBase = ImportTests.fixtures }
            #expect(ImportPasswords.count(in: .dia) == 4)
            let found = ImportPasswords.read(.dia, key: ImportPasswords.key(for: .dia))
            #expect(found.logins == [
                ImportedLogin(host: "github.com", username: "me", password: "hunter2"),
                ImportedLogin(host: "intranet.example", username: "", password: "p@ss wörd"),
            ])
            #expect(found.undecrypted == 1)
        }

        @Test func movingOverSavesThemOnce() throws {
            defer { try? FileManager.default.removeItem(at: base) }
            try makeDia()
            ImportSource.testBase = base
            defer {
                ImportSource.testBase = ImportTests.fixtures
                Passwords.all().forEach(Passwords.delete)
            }
            Passwords.all().forEach(Passwords.delete)
            let browser = Scratch.browser()
            let found = ImportPasswords.read(.dia, key: ImportPasswords.key(for: .dia))
            let bundle = ImportBundle(source: .dia, logins: found.logins, loginsMissed: found.undecrypted)
            let first = browser.migrate(bundle)
            #expect(first.passwords == 2)
            #expect(first.passwordsMissed == 1)
            #expect(Passwords.password(for: Credential(host: "github.com", username: "me")) == "hunter2")
            // Already in Hop: kept as it is, not counted again.
            #expect(browser.migrate(bundle).passwords == 0)
        }

        /// Chromium's Cookies file, version 24: each value sealed with the
        /// site's hash in front.
        func addCookies() {
            let key = ImportPasswords.stretch("test-passphrase")
            let profile = base.appendingPathComponent("Dia/User Data/Profile 2")
            var db: OpaquePointer?
            #expect(sqlite3_open(profile.appendingPathComponent("Cookies").path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            #expect(sqlite3_exec(db, """
                CREATE TABLE meta(key TEXT, value TEXT); INSERT INTO meta VALUES('version', '24');
                CREATE TABLE cookies(host_key TEXT, top_frame_site_key TEXT, name TEXT, value TEXT, encrypted_value BLOB, path TEXT,
                                     expires_utc INTEGER, is_secure INTEGER, is_httponly INTEGER, samesite INTEGER, has_expires INTEGER)
                """, nil, nil, nil) == SQLITE_OK)
            let future = Int64((Date.now.timeIntervalSince1970 + 86_400 * 30 + 11_644_473_600) * 1_000_000)
            let past = Int64((Date.now.timeIntervalSince1970 - 86_400 + 11_644_473_600) * 1_000_000)
            func sealed(_ value: String, _ host: String) -> Data {
                let plain = Data(SHA256.hash(data: Data(host.utf8))) + Data(value.utf8)
                let iv = [UInt8](repeating: 0x20, count: 16)
                var out = [UInt8](repeating: 0, count: plain.count + kCCBlockSizeAES128)
                var moved = 0
                _ = plain.withUnsafeBytes { bytes in
                    CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES128), CCOptions(kCCOptionPKCS7Padding),
                            key, key.count, iv, bytes.baseAddress, plain.count, &out, out.count, &moved)
                }
                return Data("v10".utf8) + Data(out.prefix(moved))
            }
            func unhashed(_ value: String) -> Data {
            let plain = Data(value.utf8)
            let iv = [UInt8](repeating: 0x20, count: 16)
            var out = [UInt8](repeating: 0, count: plain.count + kCCBlockSizeAES128)
            var moved = 0
            _ = plain.withUnsafeBytes { bytes in
                CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES128), CCOptions(kCCOptionPKCS7Padding),
                        key, key.count, iv, bytes.baseAddress, plain.count, &out, out.count, &moved)
            }
            return Data("v10".utf8) + Data(out.prefix(moved))
        }
        let rows: [(String, String, String, String, Data, Int64, Int, Int, Int, Int)] = [
                (".github.com", "", "user_session", "", sealed("abc123", ".github.com"), future, 1, 1, 1, 1),
                ("notion.so", "", "token_v2", "", sealed("tok", "notion.so"), 0, 1, 0, 0, 0),          // a session cookie
                (".old.example", "", "gone", "", sealed("x", ".old.example"), past, 0, 0, -1, 1),      // expired
                (".embed.example", "https://site.example", "chips", "", sealed("x", ".embed.example"), future, 1, 0, 0, 1),  // partitioned
                ("plain.example", "", "pref", "dark", Data(), future, 0, 0, 2, 1),
            (".nohash.example", "", "nohash", "", unhashed("x"), future, 0, 0, -1, 1),   // v24 without its site's hash
            ]
            for (host, top, name, value, blob, expires, secure, httpOnly, sameSite, lasts) in rows {
                var statement: OpaquePointer?
                #expect(sqlite3_prepare_v2(db, "INSERT INTO cookies VALUES(?, ?, ?, ?, ?, '/', ?, ?, ?, ?, ?)", -1, &statement, nil) == SQLITE_OK)
                let keep = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                sqlite3_bind_text(statement, 1, host, -1, keep)
                sqlite3_bind_text(statement, 2, top, -1, keep)
                sqlite3_bind_text(statement, 3, name, -1, keep)
                sqlite3_bind_text(statement, 4, value, -1, keep)
                _ = blob.withUnsafeBytes { sqlite3_bind_blob(statement, 5, $0.baseAddress, Int32(blob.count), keep) }
                sqlite3_bind_int64(statement, 6, expires)
                sqlite3_bind_int(statement, 7, Int32(secure))
                sqlite3_bind_int(statement, 8, Int32(httpOnly))
                sqlite3_bind_int(statement, 9, Int32(sameSite))
                sqlite3_bind_int(statement, 10, Int32(lasts))
                #expect(sqlite3_step(statement) == SQLITE_DONE)
                sqlite3_finalize(statement)
            }
        }

        @Test func readsCookies() throws {
            defer { try? FileManager.default.removeItem(at: base) }
            try makeDia()
            addCookies()
            ImportSource.testBase = base
            defer { ImportSource.testBase = ImportTests.fixtures }
            #expect(ImportCookies.count(in: .dia) == 4)
            let found = ImportCookies.read(.dia, key: ImportPasswords.key(for: .dia))
            let cookies = found.byProfile["Profile 2"] ?? []
            #expect(cookies.map(\.name) == ["user_session", "token_v2", "pref"])
            #expect(cookies.map(\.value) == ["abc123", "tok", "dark"])
            #expect(found.undecrypted == 1)   // the one without its hash
            #expect(cookies[1].expires == nil)
            // Without the key, the sealed ones can't be read.
            #expect(ImportCookies.read(.dia, key: nil).undecrypted == 3)

            let session = try #require(cookies[0].httpCookie)
            #expect(session.domain == ".github.com")
            #expect(session.isSecure && session.isHTTPOnly)
            #expect(session.sameSitePolicy == .sameSiteLax)
            let hostOnly = try #require(cookies[1].httpCookie)
            #expect(hostOnly.domain == "notion.so")
            #expect(hostOnly.isSessionOnly)
        }

        /// Moving over puts them in the profile's website data, where pages see them.
        @Test func movingOverSignsYouIn() async throws {
            defer { try? FileManager.default.removeItem(at: base) }
            try makeDia()
            addCookies()
            ImportSource.testBase = base
            defer { ImportSource.testBase = ImportTests.fixtures }
            let browser = Scratch.browser()
            let found = ImportCookies.read(.dia, key: ImportPasswords.key(for: .dia))
            let result = browser.migrate(ImportBundle(source: .dia, cookies: found.byProfile))
            #expect(result.cookies == 3)
            await browser.cookieImport?.value
            let stored = await browser.dataStore(for: browser.currentSpace.profileID).httpCookieStore.allCookies()
            #expect(stored.contains { $0.name == "user_session" && $0.value == "abc123" && $0.domain == ".github.com" })
            #expect(stored.contains { $0.name == "token_v2" && $0.domain == "notion.so" })
        }
    }
}

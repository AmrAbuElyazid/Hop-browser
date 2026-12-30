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
            defer { browser.library.teardownForTests() }
            let found = ImportCookies.read(.dia, key: ImportPasswords.key(for: .dia))
            _ = browser.migrate(ImportBundle(source: .dia, cookies: found.byProfile))
            #expect(await browser.cookieImport?.value == 3)
            let stored = await browser.dataStore(for: browser.currentSpace.profileID).httpCookieStore.allCookies()
            #expect(stored.contains { $0.name == "user_session" && $0.value == "abc123" && $0.domain == ".github.com" })
            #expect(stored.contains { $0.name == "token_v2" && $0.domain == "notion.so" })
        }

        /// A made-up sign-in, as Dia has it.
        private func cookie(_ name: String, _ value: String, _ domain: String) -> ImportedCookie {
            ImportedCookie(domain: domain, name: name, value: value, path: "/", expires: .now.addingTimeInterval(86_400),
                           secure: true, httpOnly: true, sameSite: 1)
        }

        private func value(_ name: String, in profile: UUID, of browser: Browser) async -> String? {
            await browser.dataStore(for: profile).httpCookieStore.allCookies().first { $0.name == name }?.value
        }

        /// Hop's own sign-ins have moved on since: moving over again brings
        /// the ones it doesn't have and leaves the rest alone.
        @Test func movingOverAgainKeepsHopsSignIns() async throws {
            ImportSource.testBase = ImportTests.fixtures
            let browser = Scratch.browser()
            defer { browser.library.teardownForTests() }
            let mine = browser.currentSpace.profileID
            _ = browser.migrate(ImportBundle(source: .dia, cookies: ["Profile 2": [cookie("sid", "from-dia", ".shop.example")]]))
            #expect(await browser.cookieImport?.value == 1)
            #expect(await value("sid", in: mine, of: browser) == "from-dia")

            // The site hands Hop a new one, and Dia signs in to another site.
            let jar = browser.dataStore(for: mine).httpCookieStore
            await jar.setCookie(try #require(cookie("sid", "newer", ".shop.example").httpCookie))
            let later = ImportBundle(source: .dia, cookies: ["Profile 2": [cookie("sid", "from-dia", ".shop.example"),
                                                                           cookie("token", "added", "news.example")]])
            _ = browser.migrate(later)
            #expect(await browser.cookieImport?.value == 1)
            #expect(await value("sid", in: mine, of: browser) == "newer")
            #expect(await value("token", in: mine, of: browser) == "added")

            // Another profile hasn't had them: they all go there.
            let work = browser.createProfile(named: "Work")
            _ = browser.migrate(later, into: work.id)
            #expect(await browser.cookieImport?.value == 2)
            #expect(await value("sid", in: work.id, of: browser) == "from-dia")

            // And back into the first one, which still has its own.
            _ = browser.migrate(later, into: mine)
            #expect(await browser.cookieImport?.value == 0)
            #expect(await value("sid", in: mine, of: browser) == "newer")
        }

        /// A site you've only seen signed out in Hop has a cookie too: the
        /// first sign-ins to come over replace it, whatever came before them.
        @Test func firstSignInsReplaceSignedOutCookies() async throws {
            ImportSource.testBase = ImportTests.fixtures
            let browser = Scratch.browser()
            defer { browser.library.teardownForTests() }
            let mine = browser.currentSpace.profileID
            await browser.dataStore(for: mine).httpCookieStore
                .setCookie(try #require(cookie("sid", "signed-out", ".shop.example").httpCookie))
            // Without sign-ins the first time.
            _ = browser.migrate(ImportBundle(source: .dia, history: ["Profile 2": Import.history(from: .dia, profile: "Profile 2")]))
            #expect(await browser.cookieImport?.value == 0)
            _ = browser.migrate(ImportBundle(source: .dia, cookies: ["Profile 2": [cookie("sid", "from-dia", ".shop.example")]]))
            #expect(await browser.cookieImport?.value == 1)
            #expect(await value("sid", in: mine, of: browser) == "from-dia")
        }

        /// Said no to macOS's question the first time, only the unencrypted
        /// cookies come over: the sign-ins still come as if for the first time.
        @Test func refusingTheKeyLeavesSignInsToCome() async throws {
            defer { try? FileManager.default.removeItem(at: base) }
            try makeDia()
            addCookies()
            ImportSource.testBase = base
            defer { ImportSource.testBase = ImportTests.fixtures }
            let browser = Scratch.browser()
            defer { browser.library.teardownForTests() }
            let mine = browser.currentSpace.profileID
            await browser.dataStore(for: mine).httpCookieStore
                .setCookie(try #require(cookie("user_session", "signed-out", ".github.com").httpCookie))
            func moveOver() async -> Int? {
                _ = browser.migrate(await ImportBundle.read(.dia, sidebar: false, history: false, archive: false, cookies: true))
                return await browser.cookieImport?.value
            }
            let key = base.appendingPathComponent("Dia/Safe Storage"), passphrase = try Data(contentsOf: key)
            try FileManager.default.removeItem(at: key)
            #expect(await moveOver() == 1)
            #expect(await value("user_session", in: mine, of: browser) == "signed-out")
            try passphrase.write(to: key)
            #expect(await moveOver() == 3)
            #expect(await value("user_session", in: mine, of: browser) == "abc123")
            #expect(await moveOver() == 0)   // one of them can't be read with the key either
        }

        /// Which profiles got them is kept over a relaunch, once they're in.
        /// A file from before Hop noted it counts as having had them.
        @Test func whereSignInsWentIsRemembered() async throws {
            ImportSource.testBase = ImportTests.fixtures
            let browser = Scratch.browser()
            defer { browser.library.teardownForTests() }
            let mine = browser.currentSpace.profileID
            func reloaded() -> [String: Set<UUID>] {
                let again = Browser.load()
                defer { again.library.teardownForTests() }
                return again.library.importedSignIns
            }
            _ = browser.migrate(ImportBundle(source: .dia, history: ["Profile 2": Import.history(from: .dia, profile: "Profile 2")]))
            browser.saveNow()
            #expect(reloaded().isEmpty)

            var state = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: Store.stateURL)) as? [String: Any])
            #expect(state.removeValue(forKey: "importedSignIns") != nil)
            try JSONSerialization.data(withJSONObject: state).write(to: Store.stateURL)
            #expect(reloaded() == ["dia:Profile 2": [mine]])

            _ = browser.migrate(ImportBundle(source: .dia, cookies: ["Profile 2": [cookie("sid", "from-dia", ".shop.example")]]))
            browser.saveNow()
            #expect(reloaded().isEmpty)   // quitting before they're in
            _ = await browser.cookieImport?.value
            browser.saveNow()
            #expect(reloaded() == ["dia:Profile 2": [mine]])
        }
    }
}

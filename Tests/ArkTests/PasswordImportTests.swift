import CommonCrypto
import Foundation
import SQLite3
import Testing
@testable import Ark

/// Reading a Chromium browser's saved passwords, from a made-up profile
/// encrypted the way Chromium does it on the Mac.
@MainActor @Suite(.serialized) struct PasswordImportTests {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("ark-pw-\(UUID().uuidString)")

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
        sqlite3_open(profile.appendingPathComponent("Login Data").path, &db)
        defer { sqlite3_close(db) }
        sqlite3_exec(db, "CREATE TABLE logins(origin_url TEXT, username_value TEXT, password_value BLOB, blacklisted_by_user INTEGER)", nil, nil, nil)
        let rows: [(String, String, Data, Int)] = [
            ("https://github.com/login", "me", v10("hunter2", key: key), 0),
            ("http://intranet.example/", "", v10("p@ss wörd", key: key), 0),
            ("android://abc@com.example/", "x", v10("nope", key: key), 0),      // not a web page
            ("https://never.example/", "x", v10("nope", key: key), 1),          // "never save here"
            ("https://plain.example/", "x", Data("cleartext".utf8), 0),         // not encrypted: refused
        ]
        for (origin, user, blob, never) in rows {
            var statement: OpaquePointer?
            sqlite3_prepare_v2(db, "INSERT INTO logins VALUES(?, ?, ?, ?)", -1, &statement, nil)
            sqlite3_bind_text(statement, 1, origin, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_text(statement, 2, user, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            _ = blob.withUnsafeBytes { sqlite3_bind_blob(statement, 3, $0.baseAddress, Int32(blob.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
            sqlite3_bind_int(statement, 4, Int32(never))
            sqlite3_step(statement)
            sqlite3_finalize(statement)
        }
    }

    @Test func readsAndDecrypts() throws {
        try makeDia()
        ImportSource.testBase = base
        defer { ImportSource.testBase = ImportTests.fixtures }
        #expect(ImportPasswords.count(in: .dia) == 4)
        let found = ImportPasswords.read(.dia)
        #expect(found.logins == [
            ImportedLogin(host: "github.com", username: "me", password: "hunter2"),
            ImportedLogin(host: "intranet.example", username: "", password: "p@ss wörd"),
        ])
        #expect(found.undecrypted == 1)
    }

    @Test func movingOverSavesThemOnce() throws {
        try makeDia()
        ImportSource.testBase = base
        defer {
            ImportSource.testBase = ImportTests.fixtures
            Passwords.all().forEach(Passwords.delete)
        }
        Passwords.all().forEach(Passwords.delete)
        let browser = Scratch.browser()
        let found = ImportPasswords.read(.dia)
        let bundle = ImportBundle(source: .dia, logins: found.logins, loginsMissed: found.undecrypted)
        let first = browser.migrate(bundle)
        #expect(first.passwords == 2)
        #expect(first.passwordsMissed == 1)
        #expect(Passwords.password(for: Credential(host: "github.com", username: "me")) == "hunter2")
        // Already in Ark: kept as it is, not counted again.
        #expect(browser.migrate(bundle).passwords == 0)
    }
}

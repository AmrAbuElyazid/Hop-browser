import Foundation
import SQLite3

/// Site icons from another browser's own cache, so pins and favorites
/// brought over show their icons at once, even for sites whose icon sits
/// somewhere Hop wouldn't guess. Chromium keeps them in each profile's
/// "Favicons" file, mapped from the pages that used them.
nonisolated enum ImportIcons {
    /// The largest icon the browser has for each of these hosts.
    static func read(_ source: ImportSource, hosts: Set<String>) -> [String: Data] {
        guard !hosts.isEmpty else { return [:] }
        var best: [String: (data: Data, width: Int)] = [:]
        for profile in source.profiles {
            let original = source.folder.appendingPathComponent("\(profile)/Favicons")
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent("hop-icons-\(UUID().uuidString).sqlite")
            guard (try? FileManager.default.copyItem(at: original, to: copy)) != nil else { continue }
            defer { try? FileManager.default.removeItem(at: copy) }
            var db: OpaquePointer?
            guard sqlite3_open_v2(copy.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { sqlite3_close(db); continue }
            defer { sqlite3_close(db) }
            let sql = """
                SELECT m.page_url, b.image_data, b.width FROM icon_mapping m
                JOIN favicon_bitmaps b ON b.icon_id = m.icon_id
                WHERE length(b.image_data) > 0 AND length(b.image_data) < 524288
                """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { continue }
            defer { sqlite3_finalize(statement) }
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let page = sqlite3_column_text(statement, 0),
                      let host = URL(string: String(cString: page))?.host()?.lowercased(), hosts.contains(host),
                      let blob = sqlite3_column_blob(statement, 1) else { continue }
                let width = Int(sqlite3_column_int(statement, 2))
                if let known = best[host], known.width >= width { continue }
                best[host] = (Data(bytes: blob, count: Int(sqlite3_column_bytes(statement, 1))), width)
            }
        }
        return best.mapValues(\.data)
    }

    /// Every host a sidebar's pages are on.
    static func hosts(in sidebar: ArcSidebar) -> Set<String> {
        func walk(_ nodes: [ArcSidebar.Node]) -> [String] {
            nodes.flatMap { node -> [String] in
                switch node {
                case .item(let item): [item.url.host()?.lowercased()].compactMap { $0 }
                case .folder(let folder): walk(folder.items)
                }
            }
        }
        let icons = sidebar.spaces.flatMap(\.favorites) + sidebar.favoritesByProfile.values.flatMap { $0 }
        return Set(sidebar.spaces.flatMap { walk($0.pinned) } + icons.compactMap { $0.url.host()?.lowercased() })
    }
}

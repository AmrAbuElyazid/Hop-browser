import Foundation
import SQLite3

/// Site icons from another browser's own cache, so pins and favorites
/// brought over show their icons at once, even for sites whose icon sits
/// somewhere Hop wouldn't guess. Chromium keeps them in each profile's
/// "Favicons" file, mapped from the pages that used them.
nonisolated enum ImportIcons {
    /// Each host's own icon: the one its home page used, else the one most
    /// of its pages used, at its largest. Not simply the largest of a host's
    /// pages: Chromium maps a redirect to where it led, so a link out through
    /// youtube.com/redirect carries the destination's icon under youtube.com.
    static func read(_ source: ImportSource, hosts: Set<String>) -> [String: Data] {
        guard !hosts.isEmpty else { return [:] }
        var best: [String: Pick] = [:]
        for profile in source.profiles {
            let original = source.folder.appendingPathComponent("\(profile)/Favicons")
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent("hop-icons-\(UUID().uuidString).sqlite")
            guard (try? FileManager.default.copyItem(at: original, to: copy)) != nil else { continue }
            defer { try? FileManager.default.removeItem(at: copy) }
            var db: OpaquePointer?
            guard sqlite3_open_v2(copy.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else { sqlite3_close(db); continue }
            defer { sqlite3_close(db) }
            for (host, pick) in picks(in: db, hosts: hosts) where best[host].map({ pick.beats($0) }) ?? true {
                best[host] = pick
            }
        }
        return best.mapValues(\.data)
    }

    /// One host's icon from one profile, and how sure it is to be the site's.
    struct Pick {
        var data: Data
        /// The site's home page used it.
        var home: Bool
        /// How many of the site's pages used it.
        var pages: Int
        var width: Int

        func beats(_ other: Pick) -> Bool {
            (home ? 1 : 0, pages, width) > (other.home ? 1 : 0, other.pages, other.width)
        }
    }

    /// Votes from the page-to-icon mappings first, without the images, then
    /// the largest image of each host's winner (or the next, if it has none).
    static func picks(in db: OpaquePointer, hosts: Set<String>) -> [String: Pick] {
        // host → icon id → (pages, used by the home page)
        var votes: [String: [Int64: (pages: Int, home: Bool)]] = [:]
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT page_url, icon_id FROM icon_mapping", -1, &statement, nil) == SQLITE_OK,
              let statement else { return [:] }
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let page = sqlite3_column_text(statement, 0), let url = URL(string: String(cString: page)),
                  let host = url.host()?.lowercased(), hosts.contains(host) else { continue }
            let icon = sqlite3_column_int64(statement, 1)
            let home = (url.path.isEmpty || url.path == "/") && url.query == nil
            var vote = votes[host]?[icon] ?? (0, false)
            vote.pages += 1
            vote.home = vote.home || home
            votes[host, default: [:]][icon] = vote
        }
        sqlite3_finalize(statement)

        var image: OpaquePointer?
        let sql = """
            SELECT image_data, width FROM favicon_bitmaps
            WHERE icon_id = ? AND length(image_data) > 0 AND length(image_data) < 524288
            ORDER BY width DESC LIMIT 1
            """
        guard sqlite3_prepare_v2(db, sql, -1, &image, nil) == SQLITE_OK, let image else { return [:] }
        defer { sqlite3_finalize(image) }
        var picks: [String: Pick] = [:]
        for (host, icons) in votes {
            let ranked = icons.sorted { ($0.value.home ? 1 : 0, $0.value.pages, $0.key) > ($1.value.home ? 1 : 0, $1.value.pages, $1.key) }
            for (icon, vote) in ranked {
                sqlite3_reset(image)
                sqlite3_bind_int64(image, 1, icon)
                guard sqlite3_step(image) == SQLITE_ROW, let blob = sqlite3_column_blob(image, 0) else { continue }
                let data = Data(bytes: blob, count: Int(sqlite3_column_bytes(image, 0)))
                picks[host] = Pick(data: data, home: vote.home, pages: vote.pages, width: Int(sqlite3_column_int(image, 1)))
                break
            }
        }
        return picks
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

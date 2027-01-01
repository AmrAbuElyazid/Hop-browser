import Foundation
import Network

enum URLInput {
    /// Endings of files people look up by name, none of them a real domain's.
    /// (.md, .py, .rs, .sh and .zip are domains too, so those open.)
    private static let fileExtensions: Set<String> = [
        "js", "mjs", "cjs", "jsx", "ts", "tsx", "vue", "json", "html", "htm", "css", "scss", "xml", "yaml", "yml", "toml",
        "ini", "cfg", "conf", "env", "lock", "log", "txt", "csv", "tsv", "sql", "plist", "ipynb",
        "swift", "kt", "go", "rb", "php", "lua", "cpp", "hpp", "cs", "exe", "dll", "jar", "dmg", "pkg", "iso", "tar", "gz", "rar",
        "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "rtf", "epub",
        "png", "jpg", "jpeg", "gif", "svg", "webp", "heic", "psd", "mp3", "mp4", "wav",
    ]

    /// What was typed, as an address, if it looks like one.
    static func directURL(_ raw: String) -> URL? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let lower = text.lowercased()
        // Never run script or open inline data from the address field.
        if lower.hasPrefix("javascript:") || lower.hasPrefix("data:") { return nil }
        // A pasted address may have spaces, but not in the site's name. Other text with one is a search.
        if text.contains(" ") {
            guard let scheme = ["http://", "https://", "file://"].first(where: lower.hasPrefix) else { return nil }
            let site = site(of: text.dropFirst(scheme.count))
            // All at once: URL would encode what's already encoded (%20) again if anything were left to do.
            let rest = text[site.endIndex...].replacingOccurrences(of: "%(?![0-9A-Fa-f]{2})", with: "%25", options: .regularExpression)
                .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.union(CharacterSet(charactersIn: "%#")))
            guard !site.contains(" "), let rest else { return nil }
            return directURL(scheme + site + rest)
        }

        if let url = URL(string: text), let scheme = url.scheme?.lowercased() {
            switch scheme {
            case "http", "https": if url.host() != nil { return url }
            case "about", "file": return url
            default: break
            }
        }

        let site = site(of: text[...])
        // An email address (or a name before a site) is something to search for.
        guard !site.contains("@") else { return nil }
        let isLocal = isLocal(text)
        let looksLikeDomain: Bool = {
            let labels = (site.split(separator: ":").first ?? "").lowercased().split(separator: ".")
            guard labels.count >= 2, let tld = labels.last, !fileExtensions.contains(String(tld)) else { return false }
            return tld.hasPrefix("xn--") || tld.count >= 2 && tld.allSatisfy(\.isLetter)
        }()
        guard isLocal || looksLikeDomain else { return nil }
        // URL takes any number for a port.
        if let port = site.split(separator: ":").last, port.allSatisfy(\.isNumber), (UInt16(port) ?? 0) == 0 { return nil }
        return URL(string: (isLocal ? "http://" : "https://") + text)
    }

    /// Whether text without a scheme starts with a site on this Mac or its
    /// network, whatever comes after it, a port that can't be one included.
    static func isLocal(_ text: String) -> Bool {
        let site = site(of: text[...]).lowercased()
        // IPv6: "[::1]:3000", or "::1", which is no address until it has brackets.
        let inBrackets = site.hasPrefix("[") ? site.dropFirst().prefix { $0 != "]" } : site[...]
        if IPv6Address(String(inBrackets)) != nil { return true }
        let parts = site.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        // A dot at the end only says the name is complete.
        let host = String(parts[0].hasSuffix(".") ? parts[0].dropLast() : parts[0])
        if host == "localhost" || [".localhost", ".local", ".home.arpa"].contains(where: host.hasSuffix) || isIPv4(host) { return true }
        // Any other name needs a port to tell it from a word, and a letter to
        // tell it from a time (12:30).
        return parts.count == 2 && !parts[1].isEmpty && parts[1].allSatisfy(\.isNumber) && host.contains(where: \.isLetter)
            && host.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
    }

    /// The site's part of an address with no scheme: up to its path, query or fragment.
    private static func site(of text: Substring) -> Substring {
        text.prefix { !"/?#".contains($0) }
    }

    /// An address the way people read it: no scheme, no "www.".
    nonisolated static func display(_ url: URL, hostOnly: Bool = false) -> String {
        if hostOnly, let host = url.host() {
            return withoutWWW(host)
        }
        var text = url.absoluteString
        for prefix in ["https://", "http://"] where text.hasPrefix(prefix) {
            text.removeFirst(prefix.count)
        }
        text = withoutWWW(text)
        if text.hasSuffix("/") { text.removeLast() }
        return text
    }

    nonisolated static func withoutWWW(_ text: String) -> String {
        text.hasPrefix("www.") ? String(text.dropFirst(4)) : text
    }

    /// Whether a page came over the internet unencrypted. Plain http is normal
    /// on this Mac and the network it's on.
    static func isNotSecure(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "http" && !isLocal(host: url.host()?.lowercased() ?? "")
    }

    private static func isLocal(host: String) -> Bool {
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") || host == "0.0.0.0" { return true }
        if isIPv4(host) {
            let parts = host.split(separator: ".").compactMap { UInt8($0) }
            return switch (parts[0], parts[1]) {
            case (127, _), (10, _), (172, 16...31), (192, 168), (169, 254): true
            default: false
            }
        }
        guard let address = IPv6Address(host) else { return false }
        return address.isAny || address.isLoopback || address.isLinkLocal || address.isUniqueLocal
    }

    private static func isIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".")
        return parts.count == 4 && parts.allSatisfy { UInt8($0) != nil }
    }
}

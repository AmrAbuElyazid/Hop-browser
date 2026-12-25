import Foundation
import Network

enum URLInput {
    /// What was typed, as an address, if it looks like one.
    static func directURL(_ raw: String) -> URL? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(" ") else { return nil }
        let lower = text.lowercased()
        // Never run script or open inline data from the address field.
        if lower.hasPrefix("javascript:") || lower.hasPrefix("data:") { return nil }

        if let url = URL(string: text), let scheme = url.scheme?.lowercased() {
            switch scheme {
            case "http", "https": if url.host() != nil { return url }
            case "about", "file": return url
            default: break
            }
        }

        // The site's part: up to its path, query or fragment.
        let hostAndPort = String(text[..<(text.firstIndex(where: { "/?#".contains($0) }) ?? text.endIndex)])
        // An email address (or a name before a site) is something to search for.
        guard !hostAndPort.contains("@") else { return nil }
        let host = String(hostAndPort.split(separator: ":").first ?? "").lowercased()
        let isLocal = host == "localhost" || host.hasSuffix(".local") || isIPv4(host)
        let looksLikeDomain: Bool = {
            let labels = host.split(separator: ".")
            guard labels.count >= 2, let tld = labels.last else { return false }
            return tld.count >= 2 && tld.allSatisfy(\.isLetter)
        }()
        guard isLocal || looksLikeDomain else { return nil }
        return URL(string: (isLocal ? "http://" : "https://") + text)
    }

    /// An address the way people read it: no scheme, no "www.".
    nonisolated static func display(_ url: URL, hostOnly: Bool = false) -> String {
        if hostOnly, let host = url.host() {
            return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }
        var text = url.absoluteString
        for prefix in ["https://", "http://"] where text.hasPrefix(prefix) {
            text.removeFirst(prefix.count)
        }
        if text.hasPrefix("www.") { text.removeFirst(4) }
        if text.hasSuffix("/") { text.removeLast() }
        return text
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

import Foundation

extension SearchEngine {
    /// Where the engine offers completions for a half-typed search, if it does.
    /// All of these answer with the OpenSearch shape: ["query", ["suggestion", …]].
    nonisolated func suggestionURL(for query: String) -> URL? {
        let base: String
        switch self {
        case .google: base = "https://suggestqueries.google.com/complete/search?client=firefox&ie=utf-8&oe=utf-8&q="
        case .duckDuckGo: base = "https://duckduckgo.com/ac/?type=list&q="
        case .kagi: base = "https://kagi.com/api/autosuggest?q="
        case .bing: base = "https://www.bing.com/osjson.aspx?query="
        case .brave: base = "https://search.brave.com/api/suggest?q="
        case .startpage: base = "https://www.startpage.com/osuggestions?q="
        case .ecosia: return nil
        }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=?#/")
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: base + encoded)
    }
}

/// Search suggestions for the command bar. Only what's typed is sent: no
/// cookies, no sign-in, nothing stored. Off in Settings › Browsing.
enum SearchSuggestions {
    private nonisolated static let maxBytes = 64 * 1024

    private nonisolated static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 4
        return URLSession(configuration: configuration)
    }()

    /// Whether this text is worth asking about. Anything with a scheme
    /// (https:, mailto:, data:…), local paths, local addresses (as
    /// `URLInput.isLocal` knows them) and anything long stay on the Mac.
    static func shouldAsk(_ text: String) -> Bool {
        let lower = text.lowercased()
        guard !text.isEmpty, text.count <= 120 else { return false }
        if ["/", "./", "../", "~", "localhost"].contains(where: lower.hasPrefix) || URLInput.isLocal(text) { return false }
        return !hasScheme(lower)
    }

    /// "mailto:x", "data:…", "https://…" have one; "example.com:8080" (a
    /// port) and "note: milk" (a space after the colon) don't. A name with no
    /// dot before a port is one on your network, and counts too.
    private static func hasScheme(_ text: String) -> Bool {
        guard let colon = text.firstIndex(of: ":") else { return false }
        let scheme = text[..<colon]
        guard scheme.contains(where: \.isLetter),
              scheme.allSatisfy({ $0.isLetter || $0.isNumber || "+-.".contains($0) }) else { return false }
        let rest = text[text.index(after: colon)...]
        guard let next = rest.first else { return true }
        if next.isWhitespace { return false }
        let port = rest.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        return !(scheme.contains(".") && port.allSatisfy(\.isNumber) && !port.isEmpty)
    }

    nonisolated static func fetch(_ query: String, engine: SearchEngine) async -> [String] {
        guard let url = engine.suggestionURL(for: query), url.scheme == "https" else { return [] }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return [] }
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count > maxBytes { return [] }
            }
            guard let array = try JSONSerialization.jsonObject(with: data) as? [Any],
                  array.count >= 2, let list = array[1] as? [Any] else { return [] }
            return list.compactMap { $0 as? String }
        } catch {
            return []
        }
    }
}

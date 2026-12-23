import Foundation
import WebKit

/// View Page Source: the page's HTML as it arrived, not as its scripts have
/// changed it since.
///
/// The page asks for its own address again, from Hop's script world, so the
/// request goes as the page's own would: its cookies, and WebKit's cache,
/// which answers when it has the page. The response streams in with a size
/// cap. A page that can't be fetched again (its policy forbids it, say)
/// shows itself as it is now, and says so. It's shown highlighted, with line
/// numbers, in a view with JavaScript off.
nonisolated struct SourcePage: Equatable, Sendable {
    var tabID: UUID
    var url: URL?
    var text: String
    /// Cut at `PageSource.limit`.
    var truncated: Bool
    /// Not the page as it arrived: the page as it is now.
    var live: Bool
}

enum PageSource {
    /// Longer sources are cut here, as they stream in.
    nonisolated static let limit = 8 << 20

    struct Fetched {
        var data: Data
        var contentType: String?
        var truncated: Bool
        /// Not the page as it arrived: the page as it is now, as UTF-8.
        var live = false
    }

    /// Fetches the page's address as the page would, and hands back its bytes.
    static let fetchScript = """
        try {
          const response = await fetch(location.href, { cache: 'force-cache', credentials: 'include' });
          const type = response.headers.get('content-type');
          const reader = response.body.getReader();
          const parts = [];
          let size = 0, truncated = false;
          for (;;) {
            const { done, value } = await reader.read();
            if (done) break;
            if (size + value.length > limit) {
              parts.push(value.subarray(0, limit - size));
              size = limit;
              truncated = true;
              reader.cancel();
              break;
            }
            parts.push(value);
            size += value.length;
          }
          const bytes = new Uint8Array(size);
          let at = 0;
          for (const part of parts) { bytes.set(part, at); at += part.length; }
          let binary = '';
          for (let i = 0; i < size; i += 0x8000) binary += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
          return { bytes: btoa(binary), type: type, truncated: truncated };
        } catch (e) {
          const doctype = document.doctype ? new XMLSerializer().serializeToString(document.doctype) + '\\n' : '';
          return { live: doctype + document.documentElement.outerHTML };
        }
        """

    static func page(for tab: BrowserTab, in webView: WKWebView) async -> SourcePage? {
        guard let fetched = await fetch(webView) else { return nil }
        return SourcePage(tabID: tab.id, url: webView.url, text: decode(fetched.data, contentType: fetched.contentType),
                          truncated: fetched.truncated, live: fetched.live)
    }

    /// The page's bytes as they arrived (a local file's, read directly), up
    /// to `limit`; else the page as it is now.
    static func fetch(_ webView: WKWebView, limit: Int = limit) async -> Fetched? {
        guard let url = webView.url else { return nil }
        if url.isFileURL, let fetched = read(url, limit: limit) { return fetched }
        guard let found = try? await webView.callAsyncJavaScript(fetchScript, arguments: ["limit": limit],
                                                                 contentWorld: .defaultClient) as? [String: Any] else { return nil }
        if let bytes = found["bytes"] as? String, let data = Data(base64Encoded: bytes) {
            return Fetched(data: data, contentType: found["type"] as? String, truncated: found["truncated"] as? Bool ?? false)
        }
        guard let live = found["live"] as? String else { return nil }
        let data = Data(live.utf8)
        return Fetched(data: data.prefix(limit), contentType: "text/html; charset=utf-8", truncated: data.count > limit, live: true)
    }

    /// A local file the page shows, read up to the cap.
    static func read(_ url: URL, limit: Int = limit) -> Fetched? {
        guard let handle = try? FileHandle(forReadingFrom: url), let data = try? handle.read(upToCount: limit + 1) else { return nil }
        try? handle.close()
        return Fetched(data: data.prefix(limit), contentType: nil, truncated: data.count > limit)
    }

    // MARK: - Text from bytes

    /// The bytes as text, in the encoding the server or the page names,
    /// else UTF-8 (anything that isn't, replaced).
    static func decode(_ data: Data, contentType: String?) -> String {
        // A byte-order mark says it first, as browsers read it.
        let start = [UInt8](data.prefix(3))
        if start.starts(with: [0xFF, 0xFE]), let text = String(data: data.dropFirst(2), encoding: .utf16LittleEndian) { return text }
        if start.starts(with: [0xFE, 0xFF]), let text = String(data: data.dropFirst(2), encoding: .utf16BigEndian) { return text }
        if start.starts(with: [0xEF, 0xBB, 0xBF]) { return String(decoding: data.dropFirst(3), as: UTF8.self) }
        if let name = charset(in: contentType) ?? metaCharset(in: data), let encoding = encoding(named: name),
           encoding != .utf8, let text = String(data: data, encoding: encoding) {
            return text
        }
        // A cut can split a character at the end; the rest still reads.
        return String(decoding: data, as: UTF8.self)
    }

    static func charset(in contentType: String?) -> String? {
        guard let contentType else { return nil }
        for part in contentType.split(separator: ";") {
            let pair = part.trimmingCharacters(in: .whitespaces)
            guard pair.lowercased().hasPrefix("charset=") else { continue }
            let value = pair.dropFirst("charset=".count).trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            return value.isEmpty ? nil : value
        }
        return nil
    }

    /// What a `<meta>` near the top says, as browsers look for it.
    static func metaCharset(in data: Data) -> String? {
        let head = String(decoding: data.prefix(1024).map { $0 < 0x80 ? $0 : 0x20 }, as: UTF8.self)
        let pattern = #"<meta[^>]*?charset\s*=\s*["']?\s*([A-Za-z0-9_.:-]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: head, range: NSRange(head.startIndex..., in: head)),
              let range = Range(match.range(at: 1), in: head) else { return nil }
        return String(head[range])
    }

    static func encoding(named name: String) -> String.Encoding? {
        // As in browsers, these labels mean Windows' Latin encoding.
        if ["iso-8859-1", "latin1", "us-ascii", "ascii"].contains(name.lowercased()) { return .windowsCP1252 }
        let cf = CFStringConvertIANACharSetNameToEncoding(name as CFString)
        guard cf != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
    }

    // MARK: - Showing it

    /// The view's page: the source, one line to a row, numbered. A long
    /// source takes a second or more, so not on the main thread.
    nonisolated static func document(for page: SourcePage, wraps: Bool) -> String {
        let lineCount = page.text.utf8.reduce(1) { $1 == 10 ? $0 + 1 : $0 }
        let gutter = max(3, String(lineCount).count)
        var notes: [String] = []
        if page.live { notes.append("The page couldn’t be fetched again, so this is the page as it is now, not as it arrived.") }
        if page.truncated { notes.append("Only the first \(limit >> 20) MB are shown.") }
        return """
            <!doctype html><html><head><meta charset="utf-8">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
            <style>
            :root { color-scheme: light dark; --gutter: \(gutter)ch; }
            body { margin: 0; background: Canvas; color: CanvasText; font: 12px/1.6 ui-monospace, SFMono-Regular, Menlo, monospace; }
            main { counter-reset: line; padding: 10px 0 48px; }
            .note { font: 12px -apple-system, sans-serif; color: GrayText; padding: 4px 16px 10px; }
            .l { position: relative; min-height: 1.6em; white-space: pre; padding: 0 16px 0 calc(var(--gutter) + 26px); }
            .wrap .l { white-space: pre-wrap; overflow-wrap: anywhere; }
            .l::before { counter-increment: line; content: counter(line); position: absolute; left: 0;
                         width: calc(var(--gutter) + 8px); text-align: right; color: GrayText; opacity: .7; }
            .t { color: #9d2f8c; } .a { color: #8a5a00; } .v { color: #2f7d32; }
            .c, .d { color: GrayText; } .c { font-style: italic; }
            @media (prefers-color-scheme: dark) { .t { color: #e38fd8; } .a { color: #e6b45e; } .v { color: #8fd18f; } }
            </style></head><body class="\(wraps ? "wrap" : "")"><main>
            \(notes.map { "<div class=\"note\">\(escape($0))</div>" }.joined())
            \(lines(highlighting: page.text))
            </main></body></html>
            """
    }

    nonisolated static func escape<S: StringProtocol>(_ text: S) -> String {
        var out = ""
        out.reserveCapacity(text.utf8.count)
        for character in text {
            switch character {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            default: out.append(character)
            }
        }
        return out
    }

    /// The source as rows, its markup coloured: tags, attribute names,
    /// values, comments and doctypes.
    nonisolated static func lines(highlighting source: String) -> String {
        var html = "<div class=\"l\">"
        for (kind, text) in tokens(source) {
            for (index, piece) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                if index > 0 { html += "</div><div class=\"l\">" }
                guard !piece.isEmpty else { continue }
                if let name = kind.className { html += "<span class=\"\(name)\">\(escape(piece))</span>" } else { html += escape(piece) }
            }
        }
        return html + "</div>"
    }

    nonisolated enum Kind: Equatable {
        case text, tag, attribute, value, comment, doctype

        var className: String? {
            switch self {
            case .text: nil
            case .tag: "t"
            case .attribute: "a"
            case .value: "v"
            case .comment: "c"
            case .doctype: "d"
            }
        }
    }

    /// The source cut into runs of one kind. Not a full HTML parser: enough
    /// to colour what a page's source is made of. Scripts and styles are
    /// read as text up to their closing tag.
    nonisolated static func tokens(_ source: String) -> [(Kind, String)] {
        let s = Array(source.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").unicodeScalars)
        let n = s.count
        var out: [(Kind, String)] = []
        func emit(_ kind: Kind, _ range: Range<Int>) {
            guard !range.isEmpty else { return }
            let text = String(String.UnicodeScalarView(s[range]))
            if let last = out.last, last.0 == kind { out[out.count - 1].1 += text } else { out.append((kind, text)) }
        }
        // ASCII only: the words looked for are tag names and markup.
        func lower(_ c: Unicode.Scalar) -> UInt32 { c.value >= 65 && c.value <= 90 ? c.value + 32 : c.value }
        func starts(_ i: Int, _ w: [Unicode.Scalar], caseless: Bool = false) -> Bool {
            guard i + w.count <= n else { return false }
            for k in 0..<w.count where caseless ? lower(s[i + k]) != lower(w[k]) : s[i + k] != w[k] { return false }
            return true
        }
        func find(_ word: String, from i: Int, caseless: Bool = false) -> Int? {
            let w = Array(word.unicodeScalars)
            guard let first = w.first else { return nil }
            var j = i
            while j < n {
                if (caseless ? lower(s[j]) == lower(first) : s[j] == first), starts(j, w, caseless: caseless) { return j }
                j += 1
            }
            return nil
        }
        func isSpace(_ c: Unicode.Scalar) -> Bool { c == " " || c == "\n" || c == "\t" || c == "\u{0C}" }
        func isLetter(_ c: Unicode.Scalar) -> Bool { (c >= "a" && c <= "z") || (c >= "A" && c <= "Z") }

        var i = 0
        var rawUntil: String?
        while i < n {
            if let raw = rawUntil {
                let end = find("</" + raw, from: i, caseless: true) ?? n
                emit(.text, i..<end)
                i = end
                rawUntil = nil
                continue
            }
            if s[i] == "<" {
                if starts(i, Array("<!--".unicodeScalars)) {
                    let end = find("-->", from: i + 4).map { $0 + 3 } ?? n
                    emit(.comment, i..<end)
                    i = end
                    continue
                }
                if i + 1 < n, s[i + 1] == "!" || s[i + 1] == "?" {
                    let end = find(">", from: i).map { $0 + 1 } ?? n
                    emit(.doctype, i..<end)
                    i = end
                    continue
                }
                if i + 1 < n, isLetter(s[i + 1]) || (s[i + 1] == "/" && i + 2 < n && isLetter(s[i + 2])) {
                    let closing = s[i + 1] == "/"
                    var j = i + (closing ? 2 : 1)
                    let nameStart = j
                    while j < n, !isSpace(s[j]), s[j] != ">", s[j] != "/" { j += 1 }
                    let name = String(String.UnicodeScalarView(s[nameStart..<j])).lowercased()
                    emit(.tag, i..<j)
                    i = j
                    while i < n {
                        let c = s[i]
                        if c == ">" { emit(.tag, i..<(i + 1)); i += 1; break }
                        if c == "/" { emit(.tag, i..<(i + 1)); i += 1; continue }
                        if isSpace(c) {
                            var k = i
                            while k < n, isSpace(s[k]) { k += 1 }
                            emit(.text, i..<k)
                            i = k
                            continue
                        }
                        if c == "=" {
                            emit(.text, i..<(i + 1))
                            i += 1
                            var k = i
                            while k < n, isSpace(s[k]) { k += 1 }
                            emit(.text, i..<k)
                            i = k
                            guard i < n else { break }
                            if s[i] == "\"" || s[i] == "'" {
                                let end = find(String(s[i]), from: i + 1).map { $0 + 1 } ?? n
                                emit(.value, i..<end)
                                i = end
                            } else {
                                var end = i
                                while end < n, !isSpace(s[end]), s[end] != ">" { end += 1 }
                                emit(.value, i..<end)
                                i = end
                            }
                            continue
                        }
                        var k = i
                        while k < n, !isSpace(s[k]), s[k] != "=", s[k] != ">", s[k] != "/" { k += 1 }
                        emit(.attribute, i..<max(k, i + 1))
                        i = max(k, i + 1)
                    }
                    if !closing, ["script", "style"].contains(name) { rawUntil = name }
                    continue
                }
            }
            let end = find("<", from: i + 1) ?? n
            emit(.text, i..<end)
            i = end
        }
        return out
    }
}

import WebKit

/// Reader mode: the article, and nothing arranged around it.
///
/// The article is found the way Readability does it: each paragraph scores
/// for the element holding it (more for long, comma-rich prose), and the
/// best holder wins, marked down for how much of it is links, since
/// navigation, related-article rails and comment threads are made of links
/// and prose isn't. It's copied out, stripped to text, headings, lists,
/// quotes, code and pictures, and shown in a view of its own with JavaScript
/// off: nothing from the page runs there.
///
/// Written for Hop; the scripts run in Hop's own world, never the page's.
struct ReaderPage: Equatable {
    var tabID: UUID
    var title: String
    var byline: String
    var site: String
    var html: String
    var baseURL: URL?
}

enum Reader {
    /// Whether the page looks like an article: a few long paragraphs.
    static let check = """
        var long = 0, total = 0;
        document.querySelectorAll('p, pre, blockquote').forEach(function (p) {
          var n = (p.textContent || '').trim().length;
          if (n >= 140) { long++; total += n; }
        });
        return long >= 3 && total >= 1200;
        """

    /// The article, or null.
    static let extract = """
        var scores = new Map();
        function add(node, value) { if (node && node.nodeType === 1) scores.set(node, (scores.get(node) || 0) + value); }
        document.querySelectorAll('p, pre, td, blockquote').forEach(function (p) {
          var text = (p.textContent || '').trim();
          if (text.length < 25) return;
          var value = 1 + text.split(',').length + Math.min(3, Math.floor(text.length / 100));
          add(p.parentElement, value);
          if (p.parentElement) add(p.parentElement.parentElement, value / 2);
        });
        var best = null, top = 0;
        scores.forEach(function (score, node) {
          var text = (node.textContent || '').length || 1, links = 0;
          node.querySelectorAll('a').forEach(function (a) { links += (a.textContent || '').length; });
          var adjusted = score * (1 - Math.min(0.9, links / text));
          if (/article/i.test(node.tagName) || node.getAttribute('itemprop') === 'articleBody') adjusted *= 1.25;
          if (adjusted > top) { top = adjusted; best = node; }
        });
        if (!best || (best.textContent || '').trim().length < 500) return null;

        var copy = best.cloneNode(true);
        var junk = 'script, style, noscript, iframe, form, button, input, select, textarea, nav, aside, footer, header, svg, canvas, dialog, [hidden], [aria-hidden=true]';
        copy.querySelectorAll(junk).forEach(function (n) { n.remove(); });
        var noise = /(share|social|related|comment|promo|newsletter|subscribe|advert|sponsor|popup|cookie|banner|byline-tools|toolbar)/i;
        copy.querySelectorAll('*').forEach(function (n) {
          var name = (n.className && n.className.baseVal === undefined ? n.className : '') + ' ' + (n.id || '');
          if (noise.test(name) && (n.textContent || '').length < 400) n.remove();
        });
        // Pictures that load late keep their address elsewhere.
        copy.querySelectorAll('img').forEach(function (img) {
          var late = img.getAttribute('data-src') || img.getAttribute('data-lazy-src') || img.getAttribute('data-original');
          if (late) img.setAttribute('src', late);
          if (img.getAttribute('data-srcset')) img.setAttribute('srcset', img.getAttribute('data-srcset'));
        });
        var keep = { href: 1, src: 1, srcset: 1, alt: 1, title: 1, colspan: 1, rowspan: 1 };
        copy.querySelectorAll('*').forEach(function (n) {
          Array.from(n.attributes).forEach(function (a) { if (!keep[a.name]) n.removeAttribute(a.name); });
          if (n.tagName === 'A' && n.href) n.setAttribute('href', n.href);
          if (n.tagName === 'IMG' && n.src) n.setAttribute('src', n.src);
        });
        function meta(name) {
          var m = document.querySelector('meta[property="' + name + '"], meta[name="' + name + '"]');
          return m ? (m.getAttribute('content') || '').trim() : '';
        }
        var heading = document.querySelector('h1');
        return {
          title: meta('og:title') || (heading ? heading.textContent.trim() : '') || document.title,
          byline: meta('author'),
          site: meta('og:site_name') || location.hostname.replace(/^www\\./, ''),
          html: copy.innerHTML
        };
        """

    static func page(for tab: BrowserTab, in webView: WKWebView) async -> ReaderPage? {
        guard let found = try? await webView.callAsyncJavaScript(extract, contentWorld: .defaultClient) as? [String: Any],
              let html = found["html"] as? String else { return nil }
        return ReaderPage(tabID: tab.id, title: found["title"] as? String ?? tab.displayTitle,
                          byline: found["byline"] as? String ?? "", site: found["site"] as? String ?? "",
                          html: html, baseURL: webView.url)
    }

    static func looksLikeArticle(_ webView: WKWebView) async -> Bool {
        (try? await webView.callAsyncJavaScript(check, contentWorld: .defaultClient) as? Bool) ?? false
    }

    /// Changes the text size of the article on show. What's at the top of the
    /// view stays there, as far through as it was: all the text above it
    /// takes more or less room now.
    static func setFontSize(_ size: Int, in webView: WKWebView) {
        webView.callAsyncJavaScript(resize, arguments: ["size": size], in: nil, in: .defaultClient)
    }

    private static let resize = """
        var main = document.querySelector('main');
        if (!main || parseFloat(getComputedStyle(main).fontSize) === size) return;
        // The first text or picture not scrolled past.
        var top = document.createRange(), walker = document.createTreeWalker(main, 5), node;
        top.selectNode(main);
        while ((node = walker.nextNode())) {
          if (node.nodeType === 3 ? !node.data.trim() : !/^(img|video|svg)$/i.test(node.nodeName)) continue;
          top.selectNode(node);
          if (top.getBoundingClientRect().bottom > 0) break;
        }
        var before = top.getBoundingClientRect();
        main.style.fontSize = size + 'px';
        var after = top.getBoundingClientRect();
        var through = before.top < 0 ? before.top / before.height : 0;
        scrollBy(0, after.top - (through ? through * after.height : before.top));
        """

    /// The page the reader view shows. The article's markup is the page's
    /// own, copied; with JavaScript off in the reader, it can't run anything.
    static func document(for page: ReaderPage, fontSize: Int) -> String {
        func escape(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
        }
        let from = [page.site, page.byline].filter { !$0.isEmpty }.map(escape).joined(separator: " · ")
        return """
            <!doctype html><html><head><meta charset="utf-8">
            <meta http-equiv="Content-Security-Policy" content="script-src 'none'; object-src 'none'">
            <style>
            :root { color-scheme: light dark; }
            body { margin: 0; background: Canvas; color: CanvasText; }
            main { max-width: 38em; margin: 0 auto; padding: 56px 28px 120px;
                   font: \(fontSize)px/1.7 ui-serif, Georgia, serif; }
            h1 { font: 650 1.65em/1.25 -apple-system, sans-serif; margin: 0 0 .3em; }
            .from { font: 13px -apple-system, sans-serif; color: GrayText; margin-bottom: 2.4em;
                    text-transform: uppercase; letter-spacing: .05em; }
            h2, h3, h4 { font-family: -apple-system, sans-serif; line-height: 1.3; margin: 1.8em 0 .5em; }
            p { margin: 0 0 1.2em; }
            img, video { max-width: 100%; height: auto; border-radius: 6px; display: block; margin: 1.4em auto; }
            figure { margin: 1.6em 0; } figcaption { font: 13px/1.5 -apple-system, sans-serif; color: GrayText; }
            a { color: LinkText; text-underline-offset: 3px; }
            pre, code { font: 0.85em ui-monospace, monospace; } pre { overflow-x: auto; padding: 12px;
                   background: color-mix(in srgb, CanvasText 6%, Canvas); border-radius: 6px; }
            blockquote { margin: 1.4em 0; padding-left: 1em; border-left: 3px solid color-mix(in srgb, CanvasText 20%, Canvas); }
            table { border-collapse: collapse; } td, th { padding: 4px 8px; border: 1px solid color-mix(in srgb, CanvasText 15%, Canvas); }
            </style></head><body><main>
            <h1>\(escape(page.title))</h1>
            \(from.isEmpty ? "" : "<div class=\"from\">\(from)</div>")
            \(page.html)
            </main></body></html>
            """
    }
}

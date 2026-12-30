// Adapted in part from Search (https://github.com/driceroland/Search),
// Sleep.swift (KeptPicture, KeptSession, KeptPlace) and KeptScroll.swift.
// Copyright (c) 2026 Office Commun. MIT License; see THIRD_PARTY_NOTICES.md.

import AppKit
import WebKit

/// Restores scroll position when returning from WebKit's back/forward cache on
/// pages that declare `history.scrollRestoration = 'manual'` (e.g. GitHub
/// issues/PRs), which WebKit otherwise resets to the top. Runs in `.defaultClient`
/// only, for the main frame; pages that scroll themselves in `pageshow` win.
enum KeptScroll {
    static let script = WKUserScript(source: """
        (function () {
          var kept = null;
          addEventListener('pagehide', function (e) {
            kept = e.persisted && history.scrollRestoration === 'manual'
              ? [window.scrollX, window.scrollY] : null;
          });
          addEventListener('pageshow', function (e) {
            var was = kept;
            kept = null;
            if (!e.persisted || !was || !(was[0] || was[1])) return;
            if (window.scrollX === 0 && window.scrollY === 0) window.scrollTo(was[0], was[1]);
          });
        })();
        """, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient)
}

/// A sleeping tab's snapshot cover stored as a JPEG file in tmp (never held in
/// memory across dozens of sleeping tabs). Private tabs stay in memory only and
/// never touch disk. Files are removed on `deinit`, and stale folders from
/// crashes are cleared on launch and quit.
final class KeptPicture: @unchecked Sendable {
    private let data: Data?
    private let file: URL?
    let size: CGSize
    private var cachedImage: NSImage?

    init(_ jpeg: Data, size: CGSize, inMemory: Bool) {
        self.size = size
        if !inMemory, let written = Self.write(jpeg) {
            file = written
            data = nil
        } else {
            file = nil
            data = jpeg
        }
    }

    @MainActor
    var image: NSImage? {
        if let cachedImage { return cachedImage }
        guard let bytes, let decoded = NSImage(data: bytes) else { return nil }
        cachedImage = decoded
        return decoded
    }

    var bytes: Data? { data ?? file.flatMap { try? Data(contentsOf: $0) } }
    var isOnDisk: Bool { file != nil }
    var path: String? { file?.path }

    deinit {
        if let file { try? FileManager.default.removeItem(at: file) }
    }

    private static let folderName: String = {
        "sh.amr.hop.sleeping" + (Store.isScratch ? "." + Store.folder.lastPathComponent : "")
    }()

    private static let folder: URL? = {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(folderName, isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        } catch {
            return nil
        }
    }()

    private static func write(_ jpeg: Data) -> URL? {
        guard let folder else { return nil }
        let file = folder.appendingPathComponent(UUID().uuidString + ".jpg")
        do {
            try jpeg.write(to: file)
            return file
        } catch {
            return nil
        }
    }

    /// Removes the entire temporary snapshot directory on clean quit.
    static func cleanUp() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(folderName, isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
    }

    /// Captures a Retina JPEG snapshot of a mounted `WKWebView` off-main for
    /// encoding. Returns `nil` for headless/hidden/zero-sized views.
    @MainActor
    static func capture(from webView: WKWebView, inMemory: Bool) async -> KeptPicture? {
        guard webView.window != nil, !webView.isHidden,
              webView.bounds.width >= 80, webView.bounds.height >= 80 else { return nil }
        let config = WKSnapshotConfiguration()
        config.rect = webView.bounds
        config.afterScreenUpdates = false
        guard let image = try? await webView.takeSnapshot(configuration: config) else { return nil }
        let size = image.size
        guard let pixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let jpeg: Data? = await Task.detached(priority: .utility) {
            let rep = NSBitmapImageRep(cgImage: pixels)
            // In points, so a Retina picture comes back at the page's size.
            rep.size = size
            return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.72])
        }.value
        guard let jpeg, !jpeg.isEmpty else { return nil }
        return KeptPicture(jpeg, size: size, inMemory: inMemory)
    }
}

/// Preserves main-frame `sessionStorage` (up to 512 KB, never for private tabs)
/// across tab sleep/wake by capturing in `.defaultClient` before teardown and
/// injecting a one-shot `.atDocumentStart` script on wake, removed on commit.
@MainActor
enum KeptSession {
    struct Key: Hashable {
        let windowID: UUID?
        let tabID: UUID
    }

    static let cap = 512 * 1024
    private static var kept: [Key: String] = [:]

    private static let readScript = """
        (() => {
          try {
            const s = sessionStorage;
            if (!s.length) return null;
            const items = [];
            for (let i = 0; i < s.length; i++) {
              const k = s.key(i);
              items.push([k, s.getItem(k)]);
            }
            return JSON.stringify([location.origin, items]);
          } catch (e) { return null; }
        })()
        """

    static func capture(from webView: WKWebView, isPrivate: Bool) async -> String? {
        guard !isPrivate else { return nil }
        let raw = try? await webView.evaluateJavaScript(readScript, in: nil, contentWorld: .defaultClient) as? String
        guard let raw, raw.utf8.count <= cap else { return nil }
        return raw
    }

    static func remember(_ storage: String?, for tabID: UUID, in windowID: UUID? = nil, keeping openIDs: Set<UUID>) {
        // Only prune entries belonging to this window so other windows' sleeping tabs stay intact.
        kept = kept.filter { $0.key.windowID != windowID || openIDs.contains($0.key.tabID) }
        kept[Key(windowID: windowID, tabID: tabID)] = storage
    }

    static func clear(for tabID: UUID, in windowID: UUID? = nil) {
        kept[Key(windowID: windowID, tabID: tabID)] = nil
    }

    static func clearAll(in windowID: UUID) {
        kept = kept.filter { $0.key.windowID != windowID }
    }

    static func move(_ tabID: UUID, from oldWindowID: UUID, to newWindowID: UUID) {
        guard let value = kept.removeValue(forKey: Key(windowID: oldWindowID, tabID: tabID)) else { return }
        kept[Key(windowID: newWindowID, tabID: tabID)] = value
    }

    static func hasKept(for tabID: UUID, in windowID: UUID? = nil) -> Bool {
        kept[Key(windowID: windowID, tabID: tabID)] != nil
    }

    static func restoreScript(for tabID: UUID, in windowID: UUID? = nil) -> WKUserScript? {
        guard let json = kept[Key(windowID: windowID, tabID: tabID)] else { return nil }
        let source = """
            (() => {
              try {
                const [origin, items] = \(json);
                if (location.origin !== origin || sessionStorage.length) return;
                for (const [k, v] of items) sessionStorage.setItem(k, v);
              } catch (e) {}
            })();
            """
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient)
    }

    @discardableResult
    static func committed(for tabID: UUID, in windowID: UUID? = nil, url: URL?) -> Bool {
        let key = Key(windowID: windowID, tabID: tabID)
        guard kept[key] != nil, let url, url.absoluteString != "about:blank" else { return false }
        kept[key] = nil
        return true
    }
}

/// Preserves the scroll position of a page's largest scrolled inner container
/// (area ≥ 25% of the viewport — e.g. Google Docs, Notion, Slack, X) across
/// tab sleep/wake, stopping immediately on user input or page self-scroll.
@MainActor
enum KeptPlace {
    struct Key: Hashable {
        let windowID: UUID?
        let tabID: UUID
    }

    private static var kept: [Key: String] = [:]

    private static let readScript = """
        (() => {
          try {
            const view = innerWidth * innerHeight;
            if (view <= 0) return null;
            let best = null, area = 0;
            const walk = document.createTreeWalker(document.body || document.documentElement, NodeFilter.SHOW_ELEMENT);
            for (let el = walk.currentNode, n = 0; el && n < 60000; el = walk.nextNode(), n++) {
              if (el === document.body || el === document.documentElement) continue;
              if (!(el.scrollTop > 0 || el.scrollLeft > 0)) continue;
              const a = el.clientWidth * el.clientHeight;
              if (a > area) { best = el; area = a; }
            }
            if (!best || area < view / 4) return null;
            const step = (el) => {
              let i = 1;
              for (let s = el.previousElementSibling; s; s = s.previousElementSibling) if (s.tagName === el.tagName) i++;
              return el.tagName.toLowerCase() + ':nth-of-type(' + i + ')';
            };
            const parts = [];
            let el = best;
            for (; el && el !== document.documentElement; el = el.parentElement) {
              if (el.id && document.querySelectorAll('#' + CSS.escape(el.id)).length === 1) {
                parts.unshift('#' + CSS.escape(el.id));
                break;
              }
              parts.unshift(step(el));
            }
            if (!el || el === document.documentElement) parts.unshift('html');
            const classes = [...best.classList].map((c) => '.' + CSS.escape(c)).join('');
            const like = classes ? best.tagName.toLowerCase() + classes : '';
            return JSON.stringify([location.href, parts.join(' > '), like, best.scrollTop, best.scrollLeft]);
          } catch (e) { return null; }
        })()
        """

    static func capture(from webView: WKWebView) async -> String? {
        let raw = try? await webView.evaluateJavaScript(readScript, in: nil, contentWorld: .defaultClient) as? String
        guard let raw, raw.utf8.count <= 16 * 1024 else { return nil }
        return raw
    }

    static func remember(_ place: String?, for tabID: UUID, in windowID: UUID? = nil, keeping openIDs: Set<UUID>) {
        kept = kept.filter { $0.key.windowID != windowID || openIDs.contains($0.key.tabID) }
        kept[Key(windowID: windowID, tabID: tabID)] = place
    }

    static func clear(for tabID: UUID, in windowID: UUID? = nil) {
        kept[Key(windowID: windowID, tabID: tabID)] = nil
    }

    static func clearAll(in windowID: UUID) {
        kept = kept.filter { $0.key.windowID != windowID }
    }

    static func move(_ tabID: UUID, from oldWindowID: UUID, to newWindowID: UUID) {
        guard let value = kept.removeValue(forKey: Key(windowID: oldWindowID, tabID: tabID)) else { return }
        kept[Key(windowID: newWindowID, tabID: tabID)] = value
    }

    static func hasKept(for tabID: UUID, in windowID: UUID? = nil) -> Bool {
        kept[Key(windowID: windowID, tabID: tabID)] != nil
    }

    static func restoreScript(for tabID: UUID, in windowID: UUID? = nil) -> WKUserScript? {
        guard let json = kept[Key(windowID: windowID, tabID: tabID)] else { return nil }
        let source = """
            (() => {
              try {
                const [href, path, like, top, left] = \(json);
                if (location.href !== href) return;
                let done = false, placed = null, timer = 0, settledAt = 0;
                const kinds = ['wheel', 'keydown', 'mousedown', 'pointerdown', 'touchstart'];
                const stop = () => {
                  done = true; clearInterval(timer);
                  for (const t of kinds) removeEventListener(t, person, true);
                };
                const person = (e) => { if (e.isTrusted) stop(); };
                for (const t of kinds) addEventListener(t, person, true);
                const find = () => {
                  let el = null;
                  try { el = document.querySelector(path); } catch (e) {}
                  if (!el && like) { try { const all = document.querySelectorAll(like); if (all.length === 1) el = all[0]; } catch (e) {} }
                  return el;
                };
                const end = Date.now() + 8000;
                const look = () => {
                  if (done) return;
                  if (Date.now() > end) return stop();
                  const el = find();
                  if (!el) return;
                  const now = [el.scrollTop, el.scrollLeft];
                  if (placed ? (now[0] !== placed[0] || now[1] !== placed[1]) && (now[0] || now[1])
                             : (now[0] || now[1])) return stop();
                  if (el.scrollHeight - el.clientHeight < top || el.scrollWidth - el.clientWidth < left) return;
                  el.scrollTop = top; el.scrollLeft = left;
                  placed = [el.scrollTop, el.scrollLeft];
                  if (placed[0] === top && placed[1] === left && !settledAt) settledAt = Date.now();
                  if (settledAt && Date.now() - settledAt > 1500) stop();
                };
                timer = setInterval(look, 100);
                addEventListener('DOMContentLoaded', look);
              } catch (e) {}
            })();
            """
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient)
    }

    @discardableResult
    static func committed(for tabID: UUID, in windowID: UUID? = nil, url: URL?) -> Bool {
        let key = Key(windowID: windowID, tabID: tabID)
        guard kept[key] != nil, let url, url.absoluteString != "about:blank" else { return false }
        kept[key] = nil
        return true
    }
}

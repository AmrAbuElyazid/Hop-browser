import AppKit
import WebKit

/// Copies text as you select it with the mouse, when Settings says so.
///
/// The script only says that you did, never what: Hop then does what ⌘C
/// does, so the text keeps its styling and the page's own copying works. It
/// runs in Hop's own world, in every frame.
enum CopyOnSelect {
    static let handlerName = "hopSelected"

    static let script = WKUserScript(source: """
        (() => {
          let press = null, before = '', changed = false;
          const field = (el) => !!el && (el.isContentEditable || /^(INPUT|TEXTAREA)$/.test(el.tagName));
          // The text, not isCollapsed, which is true for a selection inside a web component.
          const selected = () => String(getSelection());
          // On the window, ahead of anything the page listens with.
          window.addEventListener('mousedown', (event) => {
            press = event.isTrusted && event.button === 0 && !field(event.composedPath()[0]) ? event : null;
            before = press ? selected() : '';
            changed = false;
          }, true);
          // A press that selects nothing new (a slider, a button) leaves the old
          // selection as it was. Selecting the same text again changes it on the
          // way there; a quick double click can end before this is heard, but
          // its text is new.
          window.addEventListener('selectionchange', () => { changed = true; }, true);
          window.addEventListener('mouseup', (event) => {
            if (!press || !event.isTrusted || event.button !== 0) return;
            const dragged = event.clientX !== press.clientX || event.clientY !== press.clientY;
            press = null;
            if (!dragged && event.detail < 2) return;
            // Code editors draw their own text, and keep what's selected in a
            // hidden field, which can be inside a web component.
            let focused = document.activeElement;
            while (focused?.shadowRoot?.activeElement) focused = focused.shadowRoot.activeElement;
            if (field(focused)) return;
            const text = selected();
            if (text.trim() && (changed || text !== before)) webkit.messageHandlers.hopSelected.postMessage(null);
          }, true);
        })();
        """, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .defaultClient)

    /// Whether text selected in `webView` is copied. Not in a tab an agent
    /// has: its clicks are real ones to the page, and the clipboard is yours.
    static func copies(from webView: WKWebView, in browser: Browser) -> Bool {
        browser.settings.copyOnSelect
            && !browser.allPages.contains { $0.webView === webView && browser.isAgentControlled($0) }
    }
}

/// Hears the script for one page, and copies if it should.
final class CopyOnSelectHandler: NSObject, WKScriptMessageHandler {
    private weak var browser: Browser?

    init(browser: Browser) { self.browser = browser }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        // The window its tab is in now, as with sign-in forms.
        guard let webView = message.webView, let browser = Browser.owning(webView) ?? browser,
              CopyOnSelect.copies(from: webView, in: browser) else { return }
        NSApp.sendAction(#selector(NSText.copy(_:)), to: webView, from: nil)
    }
}

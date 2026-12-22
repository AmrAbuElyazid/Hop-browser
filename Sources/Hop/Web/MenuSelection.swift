import WebKit

/// The text selected where the right-click menu opens, for Hop's "Search
/// with …" (see PageView.arrange). WebKit doesn't share it: its own item
/// hands the text to macOS's search, which opens the default browser. So a
/// script in Hop's own world, in every frame, says what it is as the menu
/// opens.
enum MenuSelection {
    static let handlerName = "hopMenuSelection"

    /// Long enough for any search.
    static let longest = 2048

    static let script = WKUserScript(source: """
        (() => {
          // On the window, ahead of anything the page listens with. WebKit
          // has selected the word under the pointer by now.
          window.addEventListener('contextmenu', () => {
            let focused = document.activeElement;
            while (focused?.shadowRoot?.activeElement) focused = focused.shadowRoot.activeElement;
            let text = String(getSelection());
            // A text field's selection isn't the page's. Never a password's.
            if (focused?.type === 'password') {
              text = '';
            } else if (/^(INPUT|TEXTAREA)$/.test(focused?.tagName) && typeof focused.selectionStart === 'number') {
              text = focused.value.slice(focused.selectionStart, focused.selectionEnd) || text;
            }
            if (text.length > \(longest)) text = text.slice(0, \(longest)).replace(/[\\uD800-\\uDBFF]$/, '');
            webkit.messageHandlers.\(handlerName).postMessage(text);
          }, true);
        })();
        """, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .defaultClient)
}

/// Keeps what the script says on the page's view, for the menu about to open.
final class MenuSelectionHandler: NSObject, WKScriptMessageHandler {
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let page = message.webView as? PageView, let text = message.body as? String else { return }
        page.menuSelection = (text, .now)
    }
}

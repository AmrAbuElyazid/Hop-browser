import WebKit

/// Sign-in forms: noticing a password field getting the focus (to offer a
/// saved password) and a sign-in being sent (to offer saving it).
///
/// The script runs in Hop's own world, in every frame; pages can neither
/// see it nor post to its handler. It fills nothing by itself: filling is
/// only ever the answer to a click on Hop's bar, into the frame that asked.
enum Forms {
    static let handlerName = "hopForms"

    static let script = WKUserScript(source: """
        (function () {
          if (window.__hopForms) return;
          window.__hopForms = true;
          function post(message) { try { window.webkit.messageHandlers.hopForms.postMessage(message); } catch (e) {} }
          function hasPassword(scope) { return !!(scope || document).querySelector('input[type=password]'); }
          function shown(e) { var r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0; }
          function passwords(scope) {
            var list = (scope || document).querySelectorAll('input[type=password]');
            if (!list.length) return [];
            return Array.prototype.filter.call(list, shown);
          }
          function nameFor(password) {
            if (!password) return null;
            var scope = password.form || document;
            var inputs = Array.prototype.filter.call(scope.querySelectorAll('input'), function (i) {
              return shown(i) && /^(text|email|tel|)$/.test(i.type) && !/search/i.test((i.name || '') + (i.id || ''));
            });
            var hinted = inputs.filter(function (i) { return /username|email/.test(i.autocomplete || ''); })[0];
            if (hinted) return hinted;
            var before = inputs.filter(function (i) { return i.compareDocumentPosition(password) & Node.DOCUMENT_POSITION_FOLLOWING; });
            return before.length ? before[before.length - 1] : null;
          }
          // The second screen of a two-step sign-in often keeps the name in a
          // field out of sight. Only one that says it's a name counts.
          function nameOutOfSight(password) {
            var hidden = Array.prototype.filter.call(document.querySelectorAll('input'), function (i) {
              return i.form === password.form && /^(text|email|tel|hidden|)$/.test(i.type) && i.value && !shown(i);
            });
            // Whole words: a page picks its own section names ("section-email one-time-code").
            function says(i, word) { return (i.autocomplete || '').toLowerCase().split(/\\s+/).indexOf(word) >= 0; }
            return hidden.filter(function (i) { return says(i, 'username'); })[0]
              || hidden.filter(function (i) { return i.type === 'email' || says(i, 'email'); })[0];
          }
          // What Hop filled into a password field, and whose it is. Weak: a
          // field that leaves the page isn't kept.
          var filled = window.__hopFilled = new WeakMap();
          function signInField(t) {
            if (!(t instanceof HTMLInputElement)) return false;
            if (t.type === 'password') return true;
            if (!hasPassword(t.form || document)) return false;
            var password = passwords(t.form || document)[0];
            return !!password && nameFor(password) === t;
          }
          // The field you focused, so a fill goes to its form and no other.
          document.addEventListener('focusin', function (e) {
            if (!signInField(e.target)) return;
            window.__hopSignIn = e.target;
            post({ type: 'focus' });
          }, true);
          document.addEventListener('focusout', function (e) { if (signInField(e.target)) post({ type: 'blur' }); }, true);
          function sent(scope) {
            if (!hasPassword(scope)) return;
            var password = passwords(scope).filter(function (p) { return p.value; })[0];
            if (!password) return;
            // One Hop filled in keeps its own name, unless the page shows one.
            var ours = filled.get(password);
            var name = nameFor(password)
              || (ours && ours.password === password.value ? { value: ours.username } : nameOutOfSight(password));
            post({ type: 'submit', username: name ? name.value : '', password: password.value });
          }
          document.addEventListener('submit', function (e) { sent(e.target); }, true);
          // A click on a button that sends; not one that shows the password,
          // clears the form or switches something on and off in it.
          function toggles(button) {
            if (button.type === 'reset' || button.hasAttribute('aria-pressed') || button.hasAttribute('aria-expanded')) return true;
            var label = (button.getAttribute('aria-label') || button.getAttribute('title') || button.textContent || '').toLowerCase();
            return /\\b(show|hide|reveal|view|toggle|clear)\\b/.test(label) && label.length < 40;
          }
          document.addEventListener('click', function (e) {
            if (!hasPassword(document)) return;
            var button = e.target.closest && e.target.closest('button, input[type=submit], [role=button]');
            if (button && !toggles(button)) sent(button.form || button.closest('form') || document);
          }, true);
          document.addEventListener('keydown', function (e) {
            if (e.key === 'Enter' && signInField(e.target)) sent(e.target.form || document);
          }, true);
        })();
        """, injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: .defaultClient)

    /// Puts a name and password into the form whose field was focused, as
    /// typing would; only if the frame is still on the site the password is
    /// for (it may have moved on since the offer).
    static let fill = """
        var here = location.hostname.toLowerCase();
        var local = here === 'localhost' || here === '127.0.0.1';
        if (here !== host || !(location.protocol === 'https:' || local)) return false;
        function shown(e) { var r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0; }
        var focused = window.__hopSignIn;
        if (!focused || !focused.isConnected) return false;
        var password = focused.type === 'password' ? focused
          : Array.prototype.filter.call((focused.form || document).querySelectorAll('input[type=password]'), shown)[0];
        if (!password) return false;
        function set(input, value) {
          var setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set;
          setter.call(input, value);
          input.dispatchEvent(new Event('input', { bubbles: true }));
          input.dispatchEvent(new Event('change', { bubbles: true }));
        }
        var scope = password.form || document;
        var inputs = Array.prototype.filter.call(scope.querySelectorAll('input'), function (i) {
          return shown(i) && /^(text|email|tel|)$/.test(i.type) && !/search/i.test((i.name || '') + (i.id || ''));
        });
        var name = inputs.filter(function (i) { return /username|email/.test(i.autocomplete || ''); })[0]
          || inputs.filter(function (i) { return i.compareDocumentPosition(password) & Node.DOCUMENT_POSITION_FOLLOWING; }).pop();
        if (name && username) set(name, username);
        // First: the page may send the form as soon as it hears of the password.
        window.__hopFilled.set(password, { username: username, password: secret });
        set(password, secret);
        return true;
        """

    /// Where passwords are offered and saved: https, or this Mac.
    static func allowed(_ origin: WKSecurityOrigin) -> Bool {
        isAllowed(scheme: origin.protocol, host: origin.host)
    }

    nonisolated static func isAllowed(scheme: String, host: String) -> Bool {
        let host = host.lowercased()
        return !host.isEmpty && (scheme.lowercased() == "https" || host == "localhost" || host == "127.0.0.1")
    }
}

/// Hears the form script for one page and hands what it says to the browser.
final class FormsHandler: NSObject, WKScriptMessageHandler {
    weak var browser: Browser?

    init(browser: Browser) { self.browser = browser }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String,
              let webView = message.webView, Forms.allowed(message.frameInfo.securityOrigin) else { return }
        let frame = message.frameInfo
        let host = frame.securityOrigin.host.lowercased()
        // The window its tab is in now: a tab dragged into a new window takes its page along.
        guard let browser = Browser.owning(webView) ?? browser else { return }
        switch type {
        case "focus":
            browser.signInFocused(host: host, frame: frame, in: webView)
        case "blur":
            browser.signInBlurred()
        case "submit":
            guard let password = body["password"] as? String, !password.isEmpty else { return }
            let username = (body["username"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            browser.signInSent(host: host, username: username, password: password, in: webView)
        default:
            break
        }
    }
}

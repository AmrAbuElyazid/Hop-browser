import WebKit

/// Loads a page and waits for it to finish. A load that ends any other way,
/// or not at all, throws: waiting on would hang the whole run. Afterwards the
/// page has the delegate it had before.
final class PageLoader: NSObject, WKNavigationDelegate {
    private struct LoadError: Error, CustomStringConvertible { let description: String }

    private var expected: WKNavigation?
    private var continuation: CheckedContinuation<Void, Error>?

    /// Test pages load within a few seconds, even on CI. The limit is only
    /// for one that never will, so it leaves a slow Mac plenty of room.
    static func load(_ html: String, base: String = "https://example.test/", in webView: WKWebView,
                     timeout: Duration = .seconds(30)) async throws {
        let baseURL: URL?
        if base.isEmpty {
            baseURL = nil
        } else {
            guard let parsed = URL(string: base) else {
                throw LoadError(description: "Invalid base URL: \(base)")
            }
            baseURL = parsed
        }
        let loader = PageLoader()
        let previousDelegate = webView.navigationDelegate
        webView.navigationDelegate = loader
        let timer = Task {
            try await Task.sleep(for: timeout)
            loader.end(LoadError(description: "The page didn't finish loading within \(timeout)"))
        }
        defer {
            timer.cancel()
            webView.navigationDelegate = previousDelegate
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                loader.continuation = continuation
                if Task.isCancelled {
                    return loader.end(CancellationError())
                }
                // A page that's been closed doesn't start loading at all: say so now
                // rather than after the limit.
                guard let navigation = webView.loadHTMLString(html, baseURL: baseURL) else {
                    return loader.end(LoadError(description: "The page didn't start loading"))
                }
                loader.expected = navigation
            }
        } onCancel: {
            Task { @MainActor in
                guard loader.continuation != nil else { return }
                webView.stopLoading()
                loader.end(CancellationError())
            }
        }
    }

    private func end(_ error: Error? = nil) {
        if let error { continuation?.resume(throwing: error) } else { continuation?.resume() }
        continuation = nil
    }

    private func fail(_ navigation: WKNavigation?, _ error: Error) {
        guard expected == nil || navigation === expected else { return }
        end(LoadError(description: "The page failed to load: \(error)"))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard expected == nil || navigation === expected else { return }
        end()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        fail(navigation, error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        fail(navigation, error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        end(LoadError(description: "The page's web process ended before it finished loading"))
    }
}

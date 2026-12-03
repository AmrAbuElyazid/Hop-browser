import Testing
import WebKit

/// Every suite is nested in this one, so they run one after another: they
/// share process-wide state (the data folder, the made-up browsers'
/// location), which suites running side by side would trample.
@Suite(.serialized) enum AllTests {}

extension WKWebViewConfiguration {
    /// Pages in tests keep no website data on disk.
    static var forTests: WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        return configuration
    }
}

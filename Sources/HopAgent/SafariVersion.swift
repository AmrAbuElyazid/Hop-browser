import Foundation

public enum SafariVersion {
    /// "Version/27.x Safari/605.1.15", with the version of the Safari on this
    /// Mac, since its WebKit is the one every page runs on.
    public static let userAgentName: String = {
        for place in ["/System/Cryptexes/App/System/Applications/Safari.app", "/Applications/Safari.app"] {
            if let info = NSDictionary(contentsOfFile: place + "/Contents/Info.plist"),
               let version = info["CFBundleShortVersionString"] as? String {
                return "Version/\(version) Safari/605.1.15"
            }
        }
        return "Version/27.0 Safari/605.1.15"
    }()
}

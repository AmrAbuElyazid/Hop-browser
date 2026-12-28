import Darwin
import Foundation
import Security
import WebKit

/// Certificates you let through with Open Anyway, on the card for a page
/// that couldn't open (see PageError): a router's, or a server's of your own.
/// Each is for one site, host and port, and exactly the certificate it
/// showed. Each profile has its own, in memory only, until Hop quits; a
/// private window's go with it.
///
/// WebKit checks every other certificate itself, and what it refuses stays
/// closed. Only your click on the card adds one here: no page or agent can.
@Observable
final class CertificateExceptions {
    struct Site: Hashable {
        let host: String
        let port: Int

        private init(host: String, port: Int) {
            self.host = Self.bare(host)
            self.port = port
        }

        init?(_ url: URL?) {
            guard let url, url.scheme?.lowercased() == "https", let host = url.host(), !host.isEmpty else { return nil }
            self.init(host: host, port: url.port ?? 443)
        }

        init?(_ origin: WKSecurityOrigin) {
            guard origin.protocol.lowercased() == "https" else { return nil }
            self.init(host: origin.host, port: origin.port == 0 ? 443 : origin.port)
        }

        init(_ space: URLProtectionSpace) { self.init(host: space.host, port: space.port) }

        /// WebKit writes an IPv6 address with brackets in some places only.
        static func bare(_ host: String) -> String {
            host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        }
    }

    /// A certificate a page's load just stopped at, that you may let through.
    struct Refused: Equatable {
        let site: Site
        let certificate: Data
    }

    private var accepted: [Site: Data] = [:]

    func accept(_ refused: Refused) { accepted[refused.site] = refused.certificate }

    /// Whether you let this site's certificate through. Nothing says who is
    /// really answering there, so no lock shows, nor are passwords offered.
    func covers(_ site: Site?) -> Bool { site.map { accepted[$0] != nil } ?? false }

    /// The same for a host on any port, as a site's choices are kept.
    func covers(host: String) -> Bool {
        let key = Browser.siteKey(host: Site.bare(host))
        return accepted.keys.contains { Browser.siteKey(host: $0.host) == key }
    }

    enum Answer { case webKits, open, refuse }

    /// What to do about a server's certificate: open only the site of the
    /// page itself, not one it takes an image or a frame from. WebKit
    /// remembers a yes, and its own answer for that certificate is yes from
    /// then on, whatever the page, so those get a no. It asks only as it
    /// connects: over a connection still open, an image does load.
    func answer(to space: URLProtectionSpace, on page: URL?) -> Answer {
        guard !space.isProxy(), let trust = space.serverTrust, Self.mayBeLetThrough(trust),
              let known = accepted[Site(space)] else { return .webKits }
        guard Site(space) == Site(page) else { return .refuse }
        return known == Self.certificate(of: trust) ? .open : .webKits
    }

    /// What the card for a failed load says about its certificate.
    enum Verdict: Equatable {
        /// Nothing more: it isn't about one, or it can't be let through.
        case none
        case mayOpen(Refused)
        /// Not the one you let through here before.
        case changed
    }

    func verdict(on error: Error) -> Verdict {
        let error = error as NSError
        let codes = [NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
                     NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateNotYetValid]
        guard error.domain == NSURLErrorDomain, codes.contains(error.code), let site = Site(PageError.failingURL(error)),
              let peer = error.userInfo[NSURLErrorFailingURLPeerTrustErrorKey],
              CFGetTypeID(peer as CFTypeRef) == SecTrustGetTypeID() else { return .none }
        let trust = peer as! SecTrust
        guard let certificate = Self.certificate(of: trust) else { return .none }
        if let known = accepted[site] { return known == certificate ? .none : .changed }
        return Self.mayBeLetThrough(trust) ? .mayOpen(Refused(site: site, certificate: certificate)) : .none
    }

    /// macOS tells a certificate nothing vouches for from one that must
    /// never be let through: revoked, or refused in Keychain Access.
    private static func mayBeLetThrough(_ trust: SecTrust) -> Bool {
        var result = SecTrustResultType.invalid
        return SecTrustGetTrustResult(trust, &result) == errSecSuccess && result == .recoverableTrustFailure
    }

    /// Whether a host has told browsers never to go past a certificate they
    /// can't check (HSTS), as banks and mail do: in the list macOS comes with,
    /// or to a page in this profile. WebKit names a profile's by the whole
    /// site ("example.com" for nas.example.com), so a host counts with its
    /// site. Both are outside the public interface: without the first,
    /// every host counts, and nothing is offered.
    static func isStrict(_ host: String, in store: WKWebsiteDataStore) async -> Bool {
        typealias IsKnown = @convention(c) (CFURL, CFTypeRef?) -> UInt8
        let anyLibrary = UnsafeMutableRawPointer(bitPattern: -2)   // RTLD_DEFAULT
        guard let known = dlsym(anyLibrary, "_CFNetworkIsKnownHSTSHostWithSession") else { return true }
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = host.contains(":") ? "[\(host)]" : host
        guard let url = parts.url, unsafeBitCast(known, to: IsKnown.self)(url as CFURL, nil) == 0 else { return true }
        let records = await store.dataRecords(ofTypes: ["_WKWebsiteDataTypeHSTSCache"])
        return records.contains { isPart(host, of: $0.displayName) }
    }

    /// "nas.example.com." is the same host as "nas.example.com".
    static func isPart(_ host: String, of site: String) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return host == site || host.hasSuffix("." + site)
    }

    /// The site of the page itself, if WebKit is about to refuse its
    /// certificate over something you may decide on.
    static func refusing(_ space: URLProtectionSpace, on page: URL?) -> Site? {
        guard !space.isProxy(), let trust = space.serverTrust, mayBeLetThrough(trust), Site(space) == Site(page) else { return nil }
        return Site(space)
    }

    private static func certificate(of trust: SecTrust) -> Data? {
        (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first.map { SecCertificateCopyData($0) as Data }
    }
}

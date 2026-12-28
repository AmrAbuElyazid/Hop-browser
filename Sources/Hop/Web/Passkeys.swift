import AppKit
import AuthenticationServices
import Security
import WebKit

/// Passkeys and security keys (WebAuthn) for every site. WebKit won't do
/// WebAuthn for a browser other than Safari, even one Apple has given the
/// passkey entitlement to, so Hop does it itself: a small script takes over
/// navigator.credentials.create and .get, and Hop hands each request to
/// macOS's own passkey sheet (AuthenticationServices), with the page's
/// origin as WebKit reports it, never as the page claims it.
///
/// It's on only when Hop is signed with Apple's web browser passkey
/// entitlement (see Scripts/build.sh); otherwise pages see WebKit's own
/// WebAuthn, untouched.
///
/// Pages must not see a message handler in their own world: sites (Google's
/// sign-in among them) treat one as a sign of an embedded web view and turn
/// it away. So the page's script talks to Hop's world through DOM events on
/// a channel named per launch, and only Hop's world talks to Hop.
enum Passkeys {
    static let handlerName = "hopPasskeys"
    nonisolated static let entitlement = "com.apple.developer.web-browser.public-key-credential"

    /// Signed with the entitlement (or, in a debug build, told to pretend).
    static let isAvailable: Bool = {
        #if DEBUG
        if ProcessInfo.processInfo.environment["HOP_PASSKEYS"] == "1" { return true }
        #endif
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return (SecTaskCopyValueForEntitlement(task, entitlement as CFString, nil) as? Bool) == true
    }()

    private static let channel = "hop-pk-" + UUID().uuidString.lowercased()

    /// The two scripts, among every page's standard ones (WebFactory), so
    /// the blocker puts them back when it changes a page's set.
    static let scripts: [WKUserScript] = isAvailable ? makeScripts() : []

    private static func makeScripts() -> [WKUserScript] {
        [WKUserScript(source: relay, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .defaultClient),
         WKUserScript(source: page, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)]
    }

    /// Hop's handler, in its own world. `handler`: tests answer with one of
    /// their own, and get the scripts too.
    static func install(in controller: WKUserContentController,
                        handler: (any WKScriptMessageHandlerWithReply)? = nil) {
        guard isAvailable || handler != nil else { return }
        controller.addScriptMessageHandler(handler ?? PasskeysHandler(), contentWorld: .defaultClient, name: handlerName)
        if handler != nil { makeScripts().forEach(controller.addUserScript) }
    }

    /// Hop's world: carries requests from the page's script to Hop, and the answers back.
    private static var relay: String {
        """
        (() => {
          const CH = '\(channel)';
          // Hop tells this document's requests from any other frame's by this.
          const DOC = crypto.randomUUID ? crypto.randomUUID() : String(Math.random()).slice(2) + String(Date.now());
          const answer = (id, body) => document.dispatchEvent(new CustomEvent(CH + ':reply', { detail: JSON.stringify(Object.assign({ id }, body)) }));
          document.addEventListener(CH + ':request', (event) => {
            let request;
            try { request = JSON.parse(event.detail); } catch (e) { return; }
            if (typeof request !== 'object' || request === null || typeof request.id !== 'number') return;
            const sent = { id: DOC + ':' + request.id, kind: String(request.kind), options: request.options };
            window.webkit.messageHandlers.\(handlerName).postMessage(sent).then(
              (value) => { if (request.kind !== 'cancel') answer(request.id, { ok: true, value }); },
              (error) => { if (request.kind !== 'cancel') answer(request.id, { ok: false, name: String((error && error.message) || error) }); });
          });
        })();
        """
    }

    /// The page's world: navigator.credentials as pages expect it, for
    /// public key requests; everything else goes to WebKit as before.
    private static var page: String {
        """
        (() => {
          const CH = '\(channel)';
          const creds = navigator.credentials;
          if (!creds || !window.PublicKeyCredential || !window.CredentialsContainer) return;
          const container = CredentialsContainer.prototype;
          const nativeCreate = container.create, nativeGet = container.get;
          const toB64 = (source) => {
            const bytes = source instanceof ArrayBuffer ? new Uint8Array(source) : new Uint8Array(source.buffer, source.byteOffset, source.byteLength);
            let text = '';
            for (let i = 0; i < bytes.length; i++) text += String.fromCharCode(bytes[i]);
            return btoa(text).replace(/\\+/g, '-').replace(/\\//g, '_').replace(/=+$/, '');
          };
          const fromB64 = (text) => {
            let s = String(text).replace(/-/g, '+').replace(/_/g, '/');
            while (s.length % 4) s += '=';
            const bin = atob(s), out = new Uint8Array(bin.length);
            for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
            return out.buffer;
          };
          const descriptors = (list) => (list || []).map((d) => ({ id: toB64(d.id), transports: d.transports || [] }));
          const errorFor = (name) => new DOMException(name === 'InvalidStateError' ? 'The authenticator already has this credential.'
            : 'The request was not allowed by the user agent or the platform.', name || 'NotAllowedError');
          const aborted = (signal) => signal.reason !== undefined ? signal.reason : new DOMException('The operation was aborted.', 'AbortError');
          let next = 0;
          const waiting = new Map();
          document.addEventListener(CH + ':reply', (event) => {
            let reply;
            try { reply = JSON.parse(event.detail); } catch (e) { return; }
            const pending = waiting.get(reply.id);
            if (!pending) return;
            waiting.delete(reply.id);
            reply.ok ? pending.resolve(reply.value) : pending.reject(errorFor(reply.name));
          });
          const send = (body) => document.dispatchEvent(new CustomEvent(CH + ':request', { detail: JSON.stringify(body) }));
          const ask = (kind, options, signal) => new Promise((resolve, reject) => {
            if (signal && signal.aborted) return reject(aborted(signal));
            const id = ++next;
            waiting.set(id, { resolve, reject });
            if (signal) signal.addEventListener('abort', () => {
              if (waiting.delete(id)) { send({ id, kind: 'cancel' }); reject(aborted(signal)); }
            }, { once: true });
            send({ id, kind, options });
          });
          const define = (target, values) => {
            for (const key of Object.keys(values)) Object.defineProperty(target, key, { value: values[key], enumerable: typeof values[key] !== 'function' });
          };
          const credential = (kind, r) => {
            const response = Object.create((kind === 'create' ? AuthenticatorAttestationResponse : AuthenticatorAssertionResponse).prototype);
            const json = { clientDataJSON: r.response.clientDataJSON };
            define(response, { clientDataJSON: fromB64(r.response.clientDataJSON) });
            if (kind === 'create') {
              define(response, {
                attestationObject: fromB64(r.response.attestationObject),
                getTransports: () => (r.response.transports || []).slice(),
                getAuthenticatorData: () => fromB64(r.response.authenticatorData),
                getPublicKey: () => r.response.publicKey ? fromB64(r.response.publicKey) : null,
                getPublicKeyAlgorithm: () => r.response.publicKeyAlgorithm,
              });
              Object.assign(json, { attestationObject: r.response.attestationObject, authenticatorData: r.response.authenticatorData,
                transports: r.response.transports || [], publicKeyAlgorithm: r.response.publicKeyAlgorithm });
              if (r.response.publicKey) json.publicKey = r.response.publicKey;
            } else {
              define(response, {
                authenticatorData: fromB64(r.response.authenticatorData),
                signature: fromB64(r.response.signature),
                userHandle: r.response.userHandle ? fromB64(r.response.userHandle) : null,
              });
              Object.assign(json, { authenticatorData: r.response.authenticatorData, signature: r.response.signature,
                userHandle: r.response.userHandle || null });
            }
            const result = Object.create(PublicKeyCredential.prototype);
            define(result, {
              id: r.id, rawId: fromB64(r.id), type: 'public-key', response,
              authenticatorAttachment: r.authenticatorAttachment || null,
              getClientExtensionResults: () => Object.assign({}, r.extensions || {}),
              toJSON: () => ({ id: r.id, rawId: r.id, type: 'public-key', response: json,
                authenticatorAttachment: r.authenticatorAttachment || null, clientExtensionResults: Object.assign({}, r.extensions || {}) }),
            });
            return result;
          };
          const create = function create(options) {
            const key = options && options.publicKey;
            if (!key) return nativeCreate.apply(this, arguments);
            let request;
            try {
              request = {
                rp: { id: key.rp && key.rp.id, name: key.rp && key.rp.name },
                user: { id: toB64(key.user.id), name: key.user.name, displayName: key.user.displayName },
                challenge: toB64(key.challenge),
                algorithms: (key.pubKeyCredParams || []).filter((p) => p.type === 'public-key').map((p) => p.alg),
                excludeCredentials: descriptors(key.excludeCredentials),
                authenticatorSelection: key.authenticatorSelection || {},
                attestation: key.attestation || 'none',
                extensions: key.extensions && key.extensions.credProps ? { credProps: true } : {},
              };
            } catch (e) { return Promise.reject(new TypeError('Invalid public key options')); }
            return ask('create', request, options.signal).then((r) => credential('create', r));
          };
          const get = function get(options) {
            const key = options && options.publicKey;
            if (!key) return nativeGet.apply(this, arguments);
            // Passkeys offered in sign-in fields' autofill: not on the Mac. It
            // waits, as it does where there are none, until the page gives up.
            if (options.mediation === 'conditional') {
              return new Promise((_, reject) => { if (options.signal) options.signal.addEventListener('abort', () => reject(aborted(options.signal)), { once: true }); });
            }
            let request;
            try {
              request = { rpId: key.rpId, challenge: toB64(key.challenge), allowCredentials: descriptors(key.allowCredentials),
                          userVerification: key.userVerification || 'preferred' };
            } catch (e) { return Promise.reject(new TypeError('Invalid public key options')); }
            return ask('get', request, options.signal).then((r) => credential('get', r));
          };
          const looksNative = (fn, name) => Object.defineProperty(fn, 'toString', { value: () => 'function ' + name + '() {\\n    [native code]\\n}' });
          looksNative(create, 'create');
          looksNative(get, 'get');
          Object.defineProperty(container, 'create', { value: create, writable: true, configurable: true });
          Object.defineProperty(container, 'get', { value: get, writable: true, configurable: true });
          const yes = () => Promise.resolve(true), no = () => Promise.resolve(false);
          PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable = looksNative(yes, 'isUserVerifyingPlatformAuthenticatorAvailable');
          PublicKeyCredential.isConditionalMediationAvailable = looksNative(no, 'isConditionalMediationAvailable');
          if (PublicKeyCredential.getClientCapabilities) {
            const capabilities = () => Promise.resolve({ conditionalCreate: false, conditionalGet: false, hybridTransport: true,
              passkeyPlatformAuthenticator: true, userVerifyingPlatformAuthenticator: true, relatedOrigins: false });
            PublicKeyCredential.getClientCapabilities = looksNative(capabilities, 'getClientCapabilities');
          }
        })();
        """
    }

    // MARK: - Checking a request

    /// The origin a frame really has, as WebAuthn writes it, if it may use
    /// passkeys at all: https, or http on this Mac.
    nonisolated static func origin(scheme: String, host: String, port: Int) -> String? {
        let scheme = scheme.lowercased(), host = host.lowercased()
        guard !host.isEmpty else { return nil }
        let local = host == "localhost" || host == "127.0.0.1" || host.hasSuffix(".localhost")
        guard scheme == "https" || (scheme == "http" && local) else { return nil }
        let standard = (scheme == "https" && port == 443) || (scheme == "http" && port == 80) || port == 0
        return "\(scheme)://\(host)" + (standard ? "" : ":\(port)")
    }

    /// The relying party a page asks for must be its own host or a domain
    /// it's under, and no wider than the site itself: "login.example.com"
    /// may use "example.com", but not "com", nor "other.com".
    nonisolated static func relyingParty(_ asked: String?, host: String) -> String? {
        let host = host.lowercased()
        let rp = (asked.flatMap { $0.isEmpty ? nil : $0 } ?? host).lowercased()
        if rp == host { return rp }
        guard host.hasSuffix("." + rp), isRegistrable(rp, under: host) else { return nil }
        return rp
    }

    /// Whether a domain is one a site can own, not a public suffix such as
    /// "co.uk" or "github.io". macOS keeps the public suffix list (private
    /// suffixes included) for cookies and refuses a cookie for a public
    /// suffix, so its cookie store is asked: a throwaway one, in memory.
    nonisolated static func isRegistrable(_ domain: String, under host: String) -> Bool {
        guard let url = URL(string: "https://\(host)/"), let storage = URLSessionConfiguration.ephemeral.httpCookieStorage
        else { return false }
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": "hop=1; Domain=\(domain); Path=/; Secure"], for: url)
        guard !cookies.isEmpty else { return false }
        storage.setCookies(cookies, for: url, mainDocumentURL: url)
        return storage.cookies(for: url)?.contains { $0.name == "hop" } ?? false
    }
}

/// Hop's side of a passkey request: checks where it comes from, asks
/// macOS, and answers with what WebAuthn would. Every request is answered
/// exactly once, whether it succeeds, fails, is replaced or is given up.
final class PasskeysHandler: NSObject, WKScriptMessageHandlerWithReply {
    /// A request in flight: the frame origin that made it, and its answer.
    private final class Pending {
        let origin: String
        private var reply: ((Any?, String?) -> Void)?
        var ceremony: PasskeyCeremony?
        var isAnswered: Bool { reply == nil }

        init(origin: String, reply: @escaping (Any?, String?) -> Void) {
            self.origin = origin
            self.reply = reply
        }

        func answer(_ value: Any?, _ error: String?) {
            reply?(value, error)
            reply = nil
        }
    }

    /// By web view and the relay's per-document id.
    private var pending: [String: Pending] = [:]

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard let body = message.body as? [String: Any], let kind = body["kind"] as? String,
              let id = body["id"] as? String, !id.isEmpty, id.count < 200, let webView = message.webView else {
            return replyHandler(nil, "NotAllowedError")
        }
        let key = "\(ObjectIdentifier(webView).hashValue)/\(id)"
        // The frame's origin as WebKit knows it, never as the page says.
        let security = message.frameInfo.securityOrigin
        let origin = Passkeys.origin(scheme: security.protocol, host: security.host, port: security.port)
        if kind == "cancel" {
            // Only the frame that asked can give up its request.
            if let request = pending[key], request.origin == origin {
                pending[key] = nil
                request.answer(nil, "AbortError")
                request.ceremony?.cancel()
            }
            return replyHandler(true, nil)
        }
        guard let origin else { return replyHandler(nil, "SecurityError") }
        // A site opened in spite of its certificate could be anyone.
        if Browser.owning(webView)?.certificates(for: webView)?.covers(.init(security)) == true {
            return replyHandler(nil, "NotAllowedError")
        }
        // A frame from another site inside the page doesn't get the page's passkeys.
        if !message.frameInfo.isMainFrame {
            guard let top = webView.shownURL,
                  Passkeys.origin(scheme: top.scheme ?? "", host: top.host() ?? "", port: top.port ?? 0) == origin
            else { return replyHandler(nil, "NotAllowedError") }
        }
        guard kind == "create" || kind == "get", let options = body["options"] as? [String: Any],
              let window = TabController.windowToAsk(over: webView) else {
            return replyHandler(nil, "NotAllowedError")
        }
        if let browser = Browser.owning(webView),
           let tab = browser.allPages.first(where: { $0.webView === webView }) {
            let visible = browser.isShowing(tab) || browser.littleTabs[tab.id] === tab
            guard visible, !browser.isCovered(tab),
                  browser.liveAgentServer?.shouldSuppressPasskeys(for: tab, in: browser) != true else {
                return replyHandler(nil, "NotAllowedError")
            }
        }
        let requested = kind == "create" ? (options["rp"] as? [String: Any])?["id"] as? String : options["rpId"] as? String
        guard let rp = Passkeys.relyingParty(requested, host: security.host),
              let challenge = (options["challenge"] as? String).flatMap(Base64URL.decode) else {
            return replyHandler(nil, "SecurityError")
        }
        if let displaced = pending[key] {
            displaced.answer(nil, "NotAllowedError")
            displaced.ceremony?.cancel()
        }
        // Kept from the start, so giving up while macOS asks for consent still counts.
        let request = Pending(origin: origin, reply: replyHandler)
        pending[key] = request
        let clientData = ASPublicKeyCredentialClientData(challenge: challenge, origin: origin)
        Task { @MainActor [weak self, weak webView] in
            let platformAllowed = await PasskeyConsent.platformAllowed()
            guard !request.isAnswered else { return }
            guard let webView, TabController.windowToAsk(over: webView) === window else {
                if self?.pending[key] === request { self?.pending[key] = nil }
                return request.answer(nil, "NotAllowedError")
            }
            if let browser = Browser.owning(webView),
               let tab = browser.allPages.first(where: { $0.webView === webView }),
               !(browser.isShowing(tab) || browser.littleTabs[tab.id] === tab) || browser.isCovered(tab)
                || browser.liveAgentServer?.shouldSuppressPasskeys(for: tab, in: browser) == true {
                if self?.pending[key] === request { self?.pending[key] = nil }
                return request.answer(nil, "NotAllowedError")
            }
            guard let requests = kind == "create"
                    ? PasskeyRequests.registration(options, rp: rp, clientData: clientData, platform: platformAllowed)
                    : PasskeyRequests.assertion(options, rp: rp, clientData: clientData, platform: platformAllowed),
                  !requests.isEmpty else {
                if self?.pending[key] === request { self?.pending[key] = nil }
                return request.answer(nil, "NotAllowedError")
            }
            let ceremony = PasskeyCeremony(requests: requests, window: window) { [weak self] outcome in
                if self?.pending[key] === request { self?.pending[key] = nil }
                switch outcome {
                case .success(let value): request.answer(value, nil)
                case .failure(let name): request.answer(nil, name.rawValue)
                }
            }
            ceremony.wantsCredProps = (options["extensions"] as? [String: Any])?["credProps"] as? Bool == true
            request.ceremony = ceremony
            ceremony.start()
        }
    }
}

/// macOS asks you once whether Hop may use your passkeys; security keys need no such leave.
enum PasskeyConsent {
    static func platformAllowed() async -> Bool {
        let manager = ASAuthorizationWebBrowserPublicKeyCredentialManager()
        switch manager.authorizationStateForPlatformCredentials {
        case .authorized: return true
        case .denied: return false
        default:
            return await withCheckedContinuation { done in
                manager.requestAuthorizationForPublicKeyCredentials { done.resume(returning: $0 == .authorized) }
            }
        }
    }
}

/// WebAuthn options as the page's script sent them (base64url for bytes),
/// turned into AuthenticationServices requests.
enum PasskeyRequests {
    static func registration(_ options: [String: Any], rp: String, clientData: ASPublicKeyCredentialClientData,
                             platform: Bool) -> [ASAuthorizationRequest]? {
        guard let user = options["user"] as? [String: Any], let userID = (user["id"] as? String).flatMap(Base64URL.decode),
              let name = user["name"] as? String else { return nil }
        let displayName = (user["displayName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? name
        let selection = options["authenticatorSelection"] as? [String: Any] ?? [:]
        let attachment = selection["authenticatorAttachment"] as? String
        let verification = userVerification(selection["userVerification"] as? String)
        let excluded = descriptors(options["excludeCredentials"])
        // None named means the defaults (ES256 and RS256), as WebAuthn says.
        let named = (options["algorithms"] as? [NSNumber])?.map(\.intValue) ?? []
        let algorithms = named.isEmpty ? [-7, -257] : named
        var requests: [ASAuthorizationRequest] = []
        // Apple's passkeys are ES256 keys; a site that won't take one gets security keys only.
        if platform, attachment != "cross-platform", algorithms.contains(-7) {
            let request = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: rp)
                .createCredentialRegistrationRequest(clientData: clientData, name: name, userID: userID)
            request.displayName = displayName
            request.userVerificationPreference = verification
            request.attestationPreference = attestation(options["attestation"] as? String)
            request.excludedCredentials = excluded.map { ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: $0.id) }
            requests.append(request)
        }
        if attachment != "platform" {
            let request = ASAuthorizationSecurityKeyPublicKeyCredentialProvider(relyingPartyIdentifier: rp)
                .createCredentialRegistrationRequest(clientData: clientData, displayName: displayName, name: name, userID: userID)
            request.credentialParameters = algorithms.map { ASAuthorizationPublicKeyCredentialParameters(algorithm: ASCOSEAlgorithmIdentifier(rawValue: $0)) }
            request.userVerificationPreference = verification
            request.attestationPreference = attestation(options["attestation"] as? String)
            request.residentKeyPreference = residentKey(selection)
            request.excludedCredentials = excluded.map { securityKeyDescriptor($0) }
            requests.append(request)
        }
        return requests
    }

    static func assertion(_ options: [String: Any], rp: String, clientData: ASPublicKeyCredentialClientData,
                          platform: Bool) -> [ASAuthorizationRequest]? {
        let verification = userVerification(options["userVerification"] as? String)
        let allowed = descriptors(options["allowCredentials"])
        var requests: [ASAuthorizationRequest] = []
        if platform {
            let request = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: rp)
                .createCredentialAssertionRequest(clientData: clientData)
            request.userVerificationPreference = verification
            request.allowedCredentials = allowed.map { ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: $0.id) }
            requests.append(request)
        }
        let request = ASAuthorizationSecurityKeyPublicKeyCredentialProvider(relyingPartyIdentifier: rp)
            .createCredentialAssertionRequest(clientData: clientData)
        request.userVerificationPreference = verification
        request.allowedCredentials = allowed.map { securityKeyDescriptor($0) }
        requests.append(request)
        return requests
    }

    private struct Descriptor { var id: Data; var transports: [String] }

    private static func descriptors(_ value: Any?) -> [Descriptor] {
        ((value as? [[String: Any]]) ?? []).compactMap { item in
            (item["id"] as? String).flatMap(Base64URL.decode).map { Descriptor(id: $0, transports: item["transports"] as? [String] ?? []) }
        }
    }

    private static func securityKeyDescriptor(_ descriptor: Descriptor) -> ASAuthorizationSecurityKeyPublicKeyCredentialDescriptor {
        let known = descriptor.transports.compactMap { ASAuthorizationSecurityKeyPublicKeyCredentialDescriptor.Transport(rawValue: $0) }
        return ASAuthorizationSecurityKeyPublicKeyCredentialDescriptor(
            credentialID: descriptor.id, transports: known.isEmpty ? ASAuthorizationSecurityKeyPublicKeyCredentialDescriptor.Transport.allSupported : known)
    }

    private static func userVerification(_ value: String?) -> ASAuthorizationPublicKeyCredentialUserVerificationPreference {
        switch value {
        case "required": .required
        case "discouraged": .discouraged
        default: .preferred
        }
    }

    private static func attestation(_ value: String?) -> ASAuthorizationPublicKeyCredentialAttestationKind {
        switch value {
        case "direct": .direct
        case "indirect": .indirect
        case "enterprise": .enterprise
        default: .none
        }
    }

    private static func residentKey(_ selection: [String: Any]) -> ASAuthorizationPublicKeyCredentialResidentKeyPreference {
        if selection["requireResidentKey"] as? Bool == true { return .required }
        switch selection["residentKey"] as? String {
        case "required": return .required
        case "preferred": return .preferred
        default: return .discouraged
        }
    }
}

/// One trip through macOS's passkey sheet.
final class PasskeyCeremony: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    enum Failure: String { case notAllowed = "NotAllowedError", invalidState = "InvalidStateError" }

    enum Outcome { case success([String: Any]), failure(Failure) }

    private let controller: ASAuthorizationController
    private weak var window: NSWindow?
    /// The page asked whether a new credential is discoverable.
    var wantsCredProps = false
    /// Called once, whatever happens; the page waits on it.
    private var done: ((Outcome) -> Void)?

    init(requests: [ASAuthorizationRequest], window: NSWindow, finish: @escaping (Outcome) -> Void) {
        controller = ASAuthorizationController(authorizationRequests: requests)
        self.window = window
        self.done = finish
        super.init()
        controller.delegate = self
        controller.presentationContextProvider = self
    }

    func start() { controller.performRequests() }

    /// The page gave up (its AbortSignal): the sheet goes, and the request
    /// is answered, though the page no longer listens.
    func cancel() {
        controller.cancel()
        done?(.failure(.notAllowed))
        done = nil
    }

    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        window ?? NSApp.keyWindow ?? NSWindow()
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        let attachment = { (platform: Bool) in platform ? "platform" : "cross-platform" }
        var reply: [String: Any]?
        switch authorization.credential {
        case let made as ASAuthorizationPublicKeyCredentialRegistration:
            guard let attestation = made.rawAttestationObject else { break }
            let parsed = AttestationObject.read(attestation)
            let platform = made is ASAuthorizationPlatformPublicKeyCredentialRegistration
            var transports = platform ? ["internal", "hybrid"] : ["usb"]
            if let key = made as? ASAuthorizationSecurityKeyPublicKeyCredentialRegistration {
                transports = key.transports.map(\.rawValue)
            }
            var response: [String: Any] = [
                "clientDataJSON": Base64URL.encode(made.rawClientDataJSON),
                "attestationObject": Base64URL.encode(attestation),
                "transports": transports,
                "publicKeyAlgorithm": parsed?.algorithm ?? -7,
            ]
            if let data = parsed?.authenticatorData { response["authenticatorData"] = Base64URL.encode(data) }
            if let key = parsed?.publicKey { response["publicKey"] = Base64URL.encode(key) }
            reply = ["id": Base64URL.encode(made.credentialID), "authenticatorAttachment": attachment(platform), "response": response]
            // Apple's passkeys are always discoverable; what a security key did isn't reported, so nothing's said.
            if platform && wantsCredProps { reply?["extensions"] = ["credProps": ["rk": true]] }
        case let used as ASAuthorizationPublicKeyCredentialAssertion:
            guard let data = used.rawAuthenticatorData, let signature = used.signature else { break }
            var response: [String: Any] = [
                "clientDataJSON": Base64URL.encode(used.rawClientDataJSON),
                "authenticatorData": Base64URL.encode(data),
                "signature": Base64URL.encode(signature),
            ]
            if let user = used.userID, !user.isEmpty { response["userHandle"] = Base64URL.encode(user) }
            reply = ["id": Base64URL.encode(used.credentialID),
                     "authenticatorAttachment": attachment(used is ASAuthorizationPlatformPublicKeyCredentialAssertion),
                     "response": response]
        default:
            break
        }
        if let reply { done?(.success(reply)) } else { done?(.failure(.notAllowed)) }
        done = nil
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
        let code = (error as? ASAuthorizationError)?.code
        done?(.failure(code == .matchedExcludedCredential ? .invalidState : .notAllowed))
        done = nil
    }
}

/// WebAuthn's byte encoding: base64 with - and _, no padding.
nonisolated enum Base64URL {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ text: String) -> Data? {
        var base = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base.count % 4 != 0 { base += "=" }
        return Data(base64Encoded: base)
    }
}

/// What a page may ask of a new credential besides the attestation object:
/// its authenticator data, and its public key as SubjectPublicKeyInfo.
nonisolated struct AttestationObject {
    var authenticatorData: Data
    var algorithm: Int?
    var publicKey: Data?

    static func read(_ object: Data) -> AttestationObject? {
        var reader = CBOR.Reader(object)
        guard case .map(let top)? = reader.item(),
              case .bytes(let authData)? = top.first(where: { $0.key == .text("authData") })?.value else { return nil }
        var result = AttestationObject(authenticatorData: authData)
        // rpIdHash (32), flags (1), counter (4); with attested credential data
        // (flag 0x40): AAGUID (16), id length (2), id, then the COSE key.
        let bytes = [UInt8](authData)
        guard bytes.count > 55, bytes[32] & 0x40 != 0 else { return result }
        let length = Int(bytes[53]) << 8 | Int(bytes[54])
        guard bytes.count > 55 + length else { return result }
        var keyReader = CBOR.Reader(Data(bytes[(55 + length)...]))
        guard case .map(let key)? = keyReader.item() else { return result }
        func entry(_ label: Int) -> CBOR? { key.first(where: { $0.key == CBOR.int(label) })?.value }
        func number(_ label: Int) -> Int? { if case .int(let value)? = entry(label) { value } else { nil } }
        func blob(_ label: Int) -> Data? { if case .bytes(let value)? = entry(label) { value } else { nil } }
        result.algorithm = number(3)
        // EC2 on P-256 (ES256, Apple's passkeys): a fixed DER header, then the point.
        if number(1) == 2, number(-1) == 1, let x = blob(-2), let y = blob(-3), x.count == 32, y.count == 32 {
            let header: [UInt8] = [0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
                                   0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00, 0x04]
            result.publicKey = Data(header) + x + y
        }
        return result
    }
}

/// Just enough CBOR for attestation objects and COSE keys.
nonisolated enum CBOR: Hashable {
    case int(Int), bytes(Data), text(String), array([CBOR]), map([MapEntry]), simple(UInt8)

    struct MapEntry: Hashable { var key: CBOR; var value: CBOR }

    struct Reader {
        private let bytes: [UInt8]
        private var at = 0
        private var depth = 0

        init(_ data: Data) { bytes = [UInt8](data) }

        mutating func item() -> CBOR? {
            guard at < bytes.count, depth < 16 else { return nil }
            let head = bytes[at]
            at += 1
            let major = head >> 5
            guard let argument = argument(head & 0x1f) else { return nil }
            switch major {
            case 0: return argument <= UInt64(Int.max) ? .int(Int(argument)) : nil
            case 1: return argument < UInt64(Int.max) ? .int(-1 - Int(argument)) : nil
            case 2, 3:
                guard argument <= UInt64(bytes.count - at) else { return nil }
                let slice = Data(bytes[at..<(at + Int(argument))])
                at += Int(argument)
                return major == 2 ? .bytes(slice) : String(data: slice, encoding: .utf8).map(CBOR.text)
            case 4, 5:
                guard argument <= 1024 else { return nil }
                depth += 1
                defer { depth -= 1 }
                if major == 4 {
                    var items: [CBOR] = []
                    for _ in 0..<argument { guard let next = item() else { return nil }; items.append(next) }
                    return .array(items)
                }
                var entries: [MapEntry] = []
                for _ in 0..<argument {
                    guard let key = item(), let value = item() else { return nil }
                    entries.append(MapEntry(key: key, value: value))
                }
                return .map(entries)
            case 6: return item()   // a tag: what it tags
            default: return .simple(UInt8(truncatingIfNeeded: argument))
            }
        }

        private mutating func argument(_ info: UInt8) -> UInt64? {
            if info < 24 { return UInt64(info) }
            let size: Int
            switch info {
            case 24: size = 1
            case 25: size = 2
            case 26: size = 4
            case 27: size = 8
            default: return nil   // indefinite lengths aren't used here
            }
            guard at + size <= bytes.count else { return nil }
            var value: UInt64 = 0
            for byte in bytes[at..<(at + size)] { value = value << 8 | UInt64(byte) }
            at += size
            return value
        }
    }
}

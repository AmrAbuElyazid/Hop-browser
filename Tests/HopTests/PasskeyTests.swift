import AuthenticationServices
import Foundation
import Testing
import WebKit
@testable import Hop

extension AllTests {
    /// Passkeys can't be tried for real without Apple's entitlement, so these
    /// check everything around the passkey sheet: where requests may come
    /// from, what goes to macOS, and what pages get back.
    @MainActor @Suite struct PasskeyTests {
        @Test func originsThatMayUsePasskeys() {
            #expect(Passkeys.origin(scheme: "https", host: "Example.com", port: 443) == "https://example.com")
            #expect(Passkeys.origin(scheme: "https", host: "example.com", port: 8443) == "https://example.com:8443")
            #expect(Passkeys.origin(scheme: "http", host: "localhost", port: 3000) == "http://localhost:3000")
            #expect(Passkeys.origin(scheme: "http", host: "127.0.0.1", port: 8080) == "http://127.0.0.1:8080")
            #expect(Passkeys.origin(scheme: "http", host: "localhost", port: 80) == "http://localhost")
            #expect(Passkeys.origin(scheme: "https", host: "example.com", port: 0) == "https://example.com")
            #expect(Passkeys.origin(scheme: "http", host: "example.com", port: 80) == nil)
            #expect(Passkeys.origin(scheme: "file", host: "", port: 0) == nil)
        }

        @Test func relyingPartiesAPageMayName() {
            #expect(Passkeys.relyingParty(nil, host: "login.example.com") == "login.example.com")
            #expect(Passkeys.relyingParty("example.com", host: "login.example.com") == "example.com")
            #expect(Passkeys.relyingParty("com", host: "example.com") == nil)
            #expect(Passkeys.relyingParty("other.com", host: "example.com") == nil)
            #expect(Passkeys.relyingParty("co.uk", host: "shop.bbc.co.uk") == nil)
            #expect(Passkeys.relyingParty("bbc.co.uk", host: "shop.bbc.co.uk") == "bbc.co.uk")
            // Private suffixes too: one github.io site can't claim them all.
            #expect(Passkeys.relyingParty("github.io", host: "attacker.github.io") == nil)
            #expect(Passkeys.relyingParty("vercel.app", host: "x.vercel.app") == nil)
            #expect(Passkeys.relyingParty(nil, host: "localhost") == "localhost")
        }

        @Test func base64URLRoundTrip() {
            let bytes = Data([0xfb, 0xff, 0x00, 0x10, 0x3e])
            #expect(Base64URL.encode(bytes) == "-_8AED4")
            #expect(Base64URL.decode("-_8AED4") == bytes)
        }

        /// A "none" attestation with an ES256 key, as Apple's passkeys make.
        static func attestation(x: [UInt8], y: [UInt8]) -> Data {
            var auth = [UInt8](repeating: 0xaa, count: 32) + [0x45] + [0, 0, 0, 0] + [UInt8](repeating: 0, count: 16)
            auth += [0x00, 0x04, 1, 2, 3, 4]   // a 4-byte credential id
            auth += [0xa5, 0x01, 0x02, 0x03, 0x26, 0x20, 0x01, 0x21, 0x58, 0x20] + x + [0x22, 0x58, 0x20] + y
            var object: [UInt8] = [0xa3, 0x63] + Array("fmt".utf8) + [0x64] + Array("none".utf8)
            object += [0x67] + Array("attStmt".utf8) + [0xa0]
            object += [0x68] + Array("authData".utf8) + [0x58, UInt8(auth.count)] + auth
            return Data(object)
        }

        @Test func publicKeyFromTheAttestation() throws {
            let x = [UInt8](repeating: 0x11, count: 32), y = [UInt8](repeating: 0x22, count: 32)
            let parsed = try #require(AttestationObject.read(Self.attestation(x: x, y: y)))
            #expect(parsed.algorithm == -7)
            #expect(parsed.authenticatorData.count == 32 + 1 + 4 + 16 + 2 + 4 + 77)
            let key = try #require(parsed.publicKey)
            #expect(key.count == 91)
            #expect(key.suffix(64) == Data(x + y))
            // A real P-256 key in that shape is one Security can read.
            let real = P256Key.make()
            let spki = try #require(AttestationObject.read(Self.attestation(x: real.x, y: real.y))?.publicKey)
            #expect(SecKeyCreateWithData(spki.suffix(65) as CFData, [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
                                                                     kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary, nil) != nil)
        }

        @Test func garbageIsNotAnAttestation() {
            #expect(AttestationObject.read(Data([0xff, 0x00, 0x13])) == nil)
            #expect(AttestationObject.read(Data([0xbf])) == nil)
            #expect(AttestationObject.read(Data()) == nil)
            // Truncated authData (< 37 bytes) inside a valid CBOR map parses without crashing and yields no key.
            let shortAuth: [UInt8] = [0xa1, 0x68] + Array("authData".utf8) + [0x44, 1, 2, 3, 4]
            let parsedShort = AttestationObject.read(Data(shortAuth))
            #expect(parsedShort?.algorithm == nil)
            #expect(parsedShort?.publicKey == nil)
        }

        @Test func requestsForMacOS() throws {
            let clientData = ASPublicKeyCredentialClientData(challenge: Data([1, 2, 3]), origin: "https://example.com")
            let options: [String: Any] = [
                "user": ["id": "AQID", "name": "me@example.com", "displayName": "Me"],
                "algorithms": [-7, -257], "excludeCredentials": [["id": "AAE", "transports": ["usb"]]],
                "authenticatorSelection": ["residentKey": "required", "userVerification": "required"],
            ]
            let both = try #require(PasskeyRequests.registration(options, rp: "example.com", clientData: clientData, platform: true))
            #expect(both.count == 2)
            let platform = try #require(both.first as? ASAuthorizationPlatformPublicKeyCredentialRegistrationRequest)
            #expect(platform.relyingPartyIdentifier == "example.com")
            #expect(platform.userVerificationPreference == .required)
            #expect(platform.excludedCredentials?.count == 1)
            let key = try #require(both.last as? ASAuthorizationSecurityKeyPublicKeyCredentialRegistrationRequest)
            #expect(key.residentKeyPreference == .required)
            #expect(key.credentialParameters.map(\.algorithm.rawValue) == [-7, -257])
            // Asked for a security key only, or not allowed passkeys: no platform request.
            var crossPlatform = options
            crossPlatform["authenticatorSelection"] = ["authenticatorAttachment": "cross-platform"]
            #expect(PasskeyRequests.registration(crossPlatform, rp: "example.com", clientData: clientData, platform: true)?.count == 1)
            #expect(PasskeyRequests.registration(options, rp: "example.com", clientData: clientData, platform: false)?.count == 1)
            #expect(PasskeyRequests.assertion(["allowCredentials": [["id": "AAE"]]], rp: "example.com", clientData: clientData, platform: true)?.count == 2)
        }

        /// The page's side: navigator.credentials.create goes through Hop's
        /// world to Hop, and comes back as a PublicKeyCredential; other
        /// pages' requests still reach WebKit.
        @Test func pagesGetACredentialBack() async throws {
            let fake = FakePasskeys()
            let controller = WKUserContentController()
            Passkeys.install(in: controller, handler: fake)
            let configuration = WKWebViewConfiguration()
            configuration.userContentController = controller
            configuration.websiteDataStore = .nonPersistent()
            let webView = WKWebView(frame: .zero, configuration: configuration)
            defer { webView.closePage() }
            try await PageLoader.load("<p>hi</p>", base: "https://example.com/", in: webView)
            let result = try await webView.callAsyncJavaScript("""
                const credential = await Promise.race([
                  navigator.credentials.create({ publicKey: {
                    rp: { name: 'Example' }, user: { id: new Uint8Array([1, 2, 3]), name: 'me', displayName: 'Me' },
                    challenge: new Uint8Array([9, 9]), pubKeyCredParams: [{ type: 'public-key', alg: -7 }] } }),
                  new Promise((_, reject) => setTimeout(() => reject(new Error('passkey timeout')), 10000))
                ]);
                return [credential instanceof PublicKeyCredential, credential.id, credential.type,
                        new Uint8Array(credential.rawId).length, credential.response instanceof AuthenticatorAttestationResponse,
                        credential.response.getTransports().join(','), credential.toJSON().response.attestationObject,
                        String(navigator.credentials.create).includes('native code'), typeof window.webkit?.messageHandlers?.hopPasskeys];
                """, contentWorld: .page) as? [Any]
            let values = try #require(result)
            #expect(values[0] as? Bool == true)
            #expect(values[1] as? String == "AQIDBA")
            #expect(values[2] as? String == "public-key")
            #expect(values[3] as? Int == 4)
            #expect(values[4] as? Bool == true)
            #expect(values[5] as? String == "internal,hybrid")
            #expect(values[6] as? String == "o2NmbXQ")
            #expect(values[7] as? Bool == true)
            // The page sees no handler of Hop's.
            #expect(values[8] as? String == "undefined")
            // What Hop was asked: the page's challenge, its user, no relying party of its own.
            let asked = try #require(fake.requests.first)
            #expect(asked["kind"] as? String == "create")
            // Numbered per document, so frames can't collide or cancel each other's.
            #expect((asked["id"] as? String)?.hasSuffix(":1") == true)
            #expect(((asked["id"] as? String)?.count ?? 0) > 10)
            let options = try #require(asked["options"] as? [String: Any])
            #expect(options["challenge"] as? String == "CQk")
            #expect((options["user"] as? [String: Any])?["id"] as? String == "AQID")
        }
    }

    final class FakePasskeys: NSObject, WKScriptMessageHandlerWithReply {
        var requests: [[String: Any]] = []
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping (Any?, String?) -> Void) {
            requests.append(message.body as? [String: Any] ?? [:])
            replyHandler(["id": "AQIDBA", "authenticatorAttachment": "platform",
                          "response": ["clientDataJSON": "e30", "attestationObject": "o2NmbXQ", "authenticatorData": "AA",
                                       "transports": ["internal", "hybrid"], "publicKeyAlgorithm": -7]], nil)
        }
    }

    enum P256Key {
        static func make() -> (x: [UInt8], y: [UInt8]) {
            let key = SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256] as CFDictionary, nil)!
            let point = SecKeyCopyExternalRepresentation(SecKeyCopyPublicKey(key)!, nil)! as Data
            let bytes = [UInt8](point)
            return (Array(bytes[1...32]), Array(bytes[33...64]))
        }
    }
}

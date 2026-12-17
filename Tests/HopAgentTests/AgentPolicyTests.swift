import Foundation
import Testing
@testable import HopAgent

@Suite("AgentPolicy & Paths")
nonisolated struct AgentPolicyTests {
    @Test func sessionNameValidation() {
        #expect(AgentPaths.isValidSessionName("default"))
        #expect(AgentPaths.isValidSessionName("test-1_a.b"))
        #expect(AgentPaths.isValidSessionName("0abc"))

        #expect(!AgentPaths.isValidSessionName(""))
        #expect(!AgentPaths.isValidSessionName("-bad"))
        #expect(!AgentPaths.isValidSessionName(".hidden"))
        #expect(!AgentPaths.isValidSessionName("../escape"))
        #expect(!AgentPaths.isValidSessionName("a/b"))
        #expect(!AgentPaths.isValidSessionName("has space"))
        #expect(!AgentPaths.isValidSessionName(String(repeating: "a", count: 33)))
    }

    @Test func socketPathLengthEnforced() {
        let okPath = "/tmp/hop-ok.sock"
        #expect((try? AgentPaths.validateSocketPath(okPath)) != nil)

        let tooLong = "/" + String(repeating: "a", count: 105)
        #expect(throws: AgentError.self) {
            try AgentPaths.validateSocketPath(tooLong)
        }
    }

    @Test func navigationSchemeAndDomainPolicy() throws {
        let policy = AgentPolicy(
            allowedDomains: ["example.com", "localhost"],
            deniedDomains: ["secret.example.com"]
        )

        #expect((try? policy.validateNavigation(URL(string: "about:blank")!).get()) != nil)
        #expect((try? policy.validateNavigation(URL(string: "https://example.com/a")!).get()) != nil)
        #expect((try? policy.validateNavigation(URL(string: "https://docs.example.com/b")!).get()) != nil)
        #expect((try? policy.validateNavigation(URL(string: "http://localhost:3000/")!).get()) != nil)

        // Denied subdomain overrides allowed parent domain.
        if case .success = policy.validateNavigation(URL(string: "https://secret.example.com/")!) {
            Issue.record("Expected denied subdomain to be blocked")
        }
        if case .success = policy.validateNavigation(URL(string: "https://a.secret.example.com/")!) {
            Issue.record("Expected nested denied subdomain to be blocked")
        }
        // Unlisted domain is blocked when allowedDomains is non-empty.
        if case .success = policy.validateNavigation(URL(string: "https://evil.com/")!) {
            Issue.record("Expected unlisted domain to be blocked")
        }
        // Prefix-suffix confusion must not match.
        if case .success = policy.validateNavigation(URL(string: "https://notexample.com/")!) {
            Issue.record("Expected notexample.com not to match example.com")
        }
        // Non-web schemes must always be blocked.
        for bad in ["javascript:alert(1)", "mailto:a@b.com", "ssh://host", "vscode://file/etc/passwd", "file:///etc/hosts"] {
            if case .success = policy.validateNavigation(URL(string: bad)!) {
                Issue.record("Expected \(bad) to be blocked")
            }
        }
    }

    @Test func fileURLPolicyBlocksSymlinkAndPrefixEscape() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("hop-pol-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let allowed = base.appendingPathComponent("allowed", isDirectory: true)
        let sibling = base.appendingPathComponent("allowed2", isDirectory: true)
        try fm.createDirectory(at: allowed, withIntermediateDirectories: true)
        try fm.createDirectory(at: sibling, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let insideFile = allowed.appendingPathComponent("ok.html")
        let siblingFile = sibling.appendingPathComponent("nope.html")
        let escapeLink = allowed.appendingPathComponent("escape.html")
        try Data("ok".utf8).write(to: insideFile)
        try Data("nope".utf8).write(to: siblingFile)
        try fm.createSymbolicLink(at: escapeLink, withDestinationURL: siblingFile)

        // Default policy blocks all file:// URLs.
        if case .success = AgentPolicy.headlessDefault.validateNavigation(insideFile) {
            Issue.record("Expected default policy to block file://")
        }

        let scoped = AgentPolicy(allowedFileRoots: [allowed.path])
        #expect((try? scoped.validateNavigation(insideFile).get()) != nil)

        // Prefix trap (/.../allowed2 vs /.../allowed) must be blocked.
        if case .success = scoped.validateNavigation(siblingFile) {
            Issue.record("Expected sibling prefix directory to be blocked")
        }
        // Symlink inside allowed dir pointing outside must be blocked.
        if case .success = scoped.validateNavigation(escapeLink) {
            Issue.record("Expected symlink escape to be blocked")
        }
    }

    @Test func viewportAndGlobHelpers() {
        #expect(ViewportSize.parse("1280x800") == ViewportSize(width: 1280, height: 800))
        #expect(ViewportSize.parse("390X844") == ViewportSize(width: 390, height: 844))
        #expect(ViewportSize.parse("50x50") == nil)
        #expect(ViewportSize.parse("invalid") == nil)

        #expect(AgentPageDriver.globMatches("https://example.com/app/dashboard", pattern: "dashboard"))
        #expect(AgentPageDriver.globMatches("https://example.com/app/dashboard", pattern: "https://*.com/*/dashboard"))
        #expect(!AgentPageDriver.globMatches("https://example.com/login", pattern: "*/dashboard"))
    }

    @Test func urlParserHandlesBareHostsPortsAndLocalPaths() throws {
        #expect(try AgentURLParser.parse("localhost:3000").absoluteString == "http://localhost:3000")
        #expect(try AgentURLParser.parse("127.0.0.1:8080/api").absoluteString == "http://127.0.0.1:8080/api")
        #expect(try AgentURLParser.parse("[::1]:5173/home").absoluteString == "http://[::1]:5173/home")
        #expect(try AgentURLParser.parse("example.com:8080/x").absoluteString == "https://example.com:8080/x")
        #expect(try AgentURLParser.parse("example.com").absoluteString == "https://example.com")
        #expect(try AgentURLParser.parse("https://example.com/ok").absoluteString == "https://example.com/ok")
        #expect(try AgentURLParser.parse("about:blank").absoluteString == "about:blank")
        #expect(try AgentURLParser.parse("javascript:alert(1)").scheme == "javascript")

        // Local relative/absolute paths become file:// URLs (so policy blocks them unless --allow-file is set).
        let rel = try AgentURLParser.parse("./index.html")
        #expect(rel.isFileURL)
        if case .success = AgentPolicy.headlessDefault.validateNavigation(rel) {
            Issue.record("Expected ./index.html to be blocked by default file:// policy")
        }
    }

    @Test func policyDecodeNormalizesAndUploadRestrictsOutsideFiles() throws {
        let json = #"{"allowedDomains":["EXAMPLE.COM"],"deniedDomains":["Bad.Test"],"maxTabs":999,"idleTimeoutSeconds":-5}"#
        let decoded = try JSONDecoder().decode(AgentPolicy.self, from: Data(json.utf8))
        #expect(decoded.allowedDomains == ["example.com"])
        #expect(decoded.deniedDomains == ["bad.test"])
        #expect(decoded.maxTabs == 100)
        #expect(decoded.idleTimeoutSeconds == 900)

        // Upload validation blocks files outside allowed roots/cwd/temp.
        let fm = FileManager.default
        let isolatedRoot = fm.temporaryDirectory.appendingPathComponent("hop-up-root-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let otherRoot = fm.temporaryDirectory.appendingPathComponent("hop-up-other-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: isolatedRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: otherRoot, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: isolatedRoot)
            try? fm.removeItem(at: otherRoot)
        }
        let okFile = isolatedRoot.appendingPathComponent("ok.txt")
        let outsideFile = otherRoot.appendingPathComponent("secret.txt")
        try Data("ok".utf8).write(to: okFile)
        try Data("secret".utf8).write(to: outsideFile)

        let uploadPolicy = AgentPolicy(allowedUploadRoots: [isolatedRoot.path])
        #expect((try? uploadPolicy.validateUploadFile(okFile.path).get()) != nil)
        if case .success = uploadPolicy.validateUploadFile(outsideFile.path) {
            Issue.record("Expected upload outside allowedUploadRoots to be rejected")
        }

        // Default upload policy must NOT treat `$HOME` as an allowed root even if cwd == $HOME.
        // Use a dedicated temp directory outside $TMPDIR's default-allowed allowlist by using `/var/tmp`?
        // Better: verify via an isolated fake home outside tmp (`/tmp` is default-allowed, so also check
        // with `allowWorkingDirectory` against a fake home + a real non-tmp root or existing non-tmp file).
        let fakeHomeParent = URL(fileURLWithPath: "/private/var/tmp/hop-home-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let fakeHome = fakeHomeParent.appendingPathComponent("user", isDirectory: true)
        try fm.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fakeHomeParent) }
        let fakeHomeFile = fakeHome.appendingPathComponent(".probe")
        try Data("nope".utf8).write(to: fakeHomeFile)
        if case .success = AgentPolicy.headlessDefault.validateUploadFile(
            fakeHomeFile.path,
            workingDirectory: fakeHome.path,
            homeDirectory: fakeHome
        ) {
            Issue.record("Expected $HOME file to be rejected when daemon started in $HOME")
        }
        // Ancestor of $HOME (such as parent or `/`) must also be rejected as a default cwd root.
        if case .success = AgentPolicy.headlessDefault.validateUploadFile(
            fakeHomeFile.path,
            workingDirectory: fakeHomeParent.path,
            homeDirectory: fakeHome
        ) {
            Issue.record("Expected ancestor of $HOME to be rejected when daemon started above $HOME")
        }
    }

    @Test func cliParserPreservesFreeTextAndNumericBounds() throws {
        let (g1, c1, a1) = try AgentCLIParser.parse(["type", "--json"])
        #expect(!g1.json)
        #expect(c1 == "type")
        #expect(a1 == ["--json"])

        let (g2, c2, a2) = try AgentCLIParser.parse(["fill", "@e1", "--headed"])
        #expect(!g2.headed)
        #expect(c2 == "fill")
        #expect(a2 == ["@e1", "--headed"])

        let (g3, c3, a3) = try AgentCLIParser.parse(["eval", "--timeout"])
        #expect(c3 == "eval")
        #expect(a3 == ["--timeout"])
        #expect(g3.timeout == 35.0)

        // Fractional idle timeout must not truncate to 0, and explicit timeout bounds are enforced upfront.
        let (g4, c4, a4) = try AgentCLIParser.parse(["--idle-timeout", "0.5", "--timeout", "120", "open", "localhost:3000", "--headed"])
        #expect(c4 == "open")
        #expect(a4 == ["localhost:3000"])
        #expect(g4.idleTimeout == 0.5)
        #expect(g4.idleTimeoutExplicit)
        #expect(g4.timeout == 120.0)
        #expect(g4.timeoutExplicit)
        #expect(g4.headed)
        let daemonArgs = g4.daemonArguments(socketURL: URL(fileURLWithPath: "/tmp/x.sock"))
        #expect(daemonArgs.contains("0.5"))

        // Out-of-range --timeout and --idle-timeout are rejected upfront with invalid_params.
        for bad in [["--timeout", "0.1", "status"], ["--timeout", "500", "status"], ["--timeout", "1e18", "status"], ["--idle-timeout", "999999", "status"]] {
            #expect(throws: AgentError.self) {
                _ = try AgentCLIParser.parse(bad)
            }
        }

        // Session startup/policy flag reporting.
        let (gPolicy, _, _) = try AgentCLIParser.parse(["--allow-domain", "example.com", "--no-eval", "goto", "https://example.com"])
        #expect(gPolicy.sessionPolicyFlagNames == ["--allow-domain", "--no-eval"])
        #expect(gPolicy.headlessOnlyLiveFlagNames == ["--allow-domain", "--no-eval"])

        // Live-mode flags work before or after non-free-text commands, but free-text commands preserve them.
        let (g5, c5, a5) = try AgentCLIParser.parse(["connect", "--live", "--scope", "agent", "--readonly", "--debug", "--export"])
        #expect(g5.live)
        #expect(g5.debug)
        #expect(c5 == "connect")
        #expect(a5 == ["--scope", "agent", "--readonly", "--export"])

        let (g6, c6, a6) = try AgentCLIParser.parse(["fill", "@e1", "--live"])
        #expect(!g6.live)
        #expect(c6 == "fill")
        #expect(a6 == ["@e1", "--live"])

        let (g7, c7, a7) = try AgentCLIParser.parse(["tabs", "--live", "--token", "abc123", "--json"])
        #expect(g7.live)
        #expect(g7.token == "abc123")
        #expect(g7.json)
        #expect(c7 == "tabs")
        #expect(a7.isEmpty)
    }

    @Test func tokensAndPeerIdentityAncestry() {
        let t1 = AgentToken.generate()
        let t2 = AgentToken.generate()
        #expect(t1.count == 64)
        #expect(t2.count == 64)
        #expect(t1 != t2)
        #expect(AgentToken.constantTimeEquals(t1, t1))
        #expect(!AgentToken.constantTimeEquals(t1, t2))
        #expect(!AgentToken.constantTimeEquals("", ""))

        let claudePeer = PeerIdentity(
            uid: 501,
            pid: 4200,
            executablePath: "/Applications/Hop.app/Contents/Helpers/hop",
            ancestors: [
                PeerProcess(pid: 4199, name: "zsh", executablePath: "/bin/zsh"),
                PeerProcess(pid: 4100, name: "claude", executablePath: "/Users/amr/.local/bin/claude"),
            ]
        )
        #expect(claudePeer.displayName == "Claude (via hop)")
        #expect(claudePeer.ancestrySummary.contains("claude"))

        // Substring trap: "strategy" must NOT falsely identify as "Antigravity" ("agy").
        let strategyPeer = PeerIdentity(
            uid: 501,
            pid: 4201,
            executablePath: "/Applications/Hop.app/Contents/Helpers/hop",
            ancestors: [
                PeerProcess(pid: 4101, name: "strategy-runner", executablePath: "/tmp/strategy/strategy-runner"),
            ]
        )
        #expect(strategyPeer.displayName == "strategy-runner (via hop)")

        // Detached hop binary (ppid == 1 -> no ancestors) is visibly labeled detached.
        let detachedPeer = PeerIdentity(
            uid: 501,
            pid: 4202,
            executablePath: "/Applications/Hop.app/Contents/Helpers/hop",
            ancestors: []
        )
        #expect(detachedPeer.displayName == "hop (detached, pid 4202)")
    }

    @Test func outputFileValidationBlocksArbitraryAndSymlinkTargets() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("hop-out-val-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let allowed = base.appendingPathComponent("allowed", isDirectory: true)
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        try fm.createDirectory(at: allowed, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let policy = AgentPolicy(allowedFileRoots: [allowed.path])
        let homePath = fm.homeDirectoryForCurrentUser.path

        // Non-.png extension (e.g. ~/.zshrc) is always blocked.
        if case .failure(let err) = policy.validateOutputFile("~/.zshrc", requiredExtension: "png", restrictToAllowedRoots: true, workingDirectory: homePath) {
            #expect(err.code == "policy_blocked")
        } else {
            Issue.record("Expected ~/.zshrc to be blocked")
        }

        // Symlink target is blocked even inside temp.
        let realTarget = outside.appendingPathComponent("real.png")
        try Data([1, 2, 3]).write(to: realTarget)
        let symTarget = allowed.appendingPathComponent("link.png")
        try fm.createSymbolicLink(at: symTarget, withDestinationURL: realTarget)
        if case .failure(let err) = policy.validateOutputFile(symTarget.path, requiredExtension: "png", restrictToAllowedRoots: true) {
            #expect(err.code == "policy_blocked")
        } else {
            Issue.record("Expected symlink output target to be blocked")
        }

        // Writing inside $HOME (not temp, not --allow-file, and $HOME cwd is never implicitly allowed) is blocked.
        let inHome = fm.homeDirectoryForCurrentUser.appendingPathComponent("hop-should-not-write-\(UUID().uuidString.prefix(6)).png")
        if case .failure(let err) = policy.validateOutputFile(inHome.path, requiredExtension: "png", restrictToAllowedRoots: true, workingDirectory: homePath) {
            #expect(err.code == "policy_blocked")
        } else {
            Issue.record("Expected $HOME output path to be blocked when cwd is $HOME")
        }

        // Read-only mode blocks overwriting an existing file even inside temp.
        if case .failure(let err) = policy.validateOutputFile(realTarget.path, requiredExtension: "png", restrictToTempNoOverwrite: true) {
            #expect(err.code == "policy_blocked")
        } else {
            Issue.record("Expected read-only overwrite to be blocked")
        }

        // Valid fresh .png inside temp and --allow-file succeeds.
        let validNew = allowed.appendingPathComponent("nested/new-shot.png")
        if case .success(let resolved) = policy.validateOutputFile(validNew.path, requiredExtension: "png", restrictToAllowedRoots: true) {
            #expect(resolved.lastPathComponent == "new-shot.png")
        } else {
            Issue.record("Expected valid path inside --allow-file root to succeed")
        }
    }
}

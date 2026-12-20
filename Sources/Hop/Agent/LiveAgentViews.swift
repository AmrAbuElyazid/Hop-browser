import AppKit
import Darwin
import HopAgent
import SwiftUI

// MARK: - CLI & Skill Installer

@MainActor
enum HopCLIInstaller {
    enum Status: Equatable {
        case installed(path: String)
        case translocated
        case unbundled
        case notInstalled

        var label: String {
            switch self {
            case .installed(let path): "Installed at \(path)"
            case .translocated: "Move Hop.app to Applications first"
            case .unbundled: "Available when running from Hop.app"
            case .notInstalled: "Not installed"
            }
        }
    }

    static var isTranslocated: Bool {
        Bundle.main.bundleURL.path.contains("/AppTranslocation/")
    }

    static var bundledHelperURL: URL? {
        guard !isTranslocated else { return nil }
        let candidate = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/hop", isDirectory: false)
        return FileManager.default.isExecutableFile(atPath: candidate.path) ? candidate : nil
    }

    static var localBinURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/bin/hop", isDirectory: false)
    }

    static let homebrewBinURL = URL(fileURLWithPath: "/opt/homebrew/bin/hop", isDirectory: false)
    static let usrLocalBinURL = URL(fileURLWithPath: "/usr/local/bin/hop", isDirectory: false)

    static func status() -> Status {
        if isTranslocated { return .translocated }
        guard let helper = bundledHelperURL else { return .unbundled }
        let expected = helper.resolvingSymlinksInPath().path
        for link in [homebrewBinURL, usrLocalBinURL, localBinURL] {
            if let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path) {
                let resolved = URL(fileURLWithPath: dest, relativeTo: link.deletingLastPathComponent())
                    .resolvingSymlinksInPath().path
                if resolved == expected {
                    return .installed(path: link.path)
                }
            }
        }
        return .notInstalled
    }

    static func installInteractive() {
        if isTranslocated {
            let alert = NSAlert()
            alert.messageText = "Move Hop to Applications First"
            alert.informativeText = "Hop is currently running from a temporary App Translocation folder (Downloads). Quit Hop, drag Hop.app into your Applications folder, reopen it from there, and install the command line tool again."
            alert.addButton(withTitle: "OK")
            alert.runModal()
            return
        }
        guard let helper = bundledHelperURL else {
            let alert = NSAlert()
            alert.messageText = "Command Line Tool Unavailable"
            alert.informativeText = "Build and launch Hop.app (Scripts/build.sh) to install the bundled hop command line tool."
            alert.addButton(withTitle: "OK")
            alert.runModal()
            return
        }

        // First try /usr/local/bin/hop if writable.
        switch tryInstallSymlink(from: usrLocalBinURL, to: helper) {
        case .installed:
            showInstalledAlert(at: usrLocalBinURL.path, inPathHint: nil)
            return
        case .conflict(let existingDescription):
            let confirm = NSAlert()
            confirm.messageText = "Replace existing /usr/local/bin/hop?"
            confirm.informativeText = "/usr/local/bin/hop already exists (\(existingDescription))."
            confirm.addButton(withTitle: "Replace").hasDestructiveAction = true
            confirm.addButton(withTitle: "Install to ~/.local/bin/hop Instead")
            confirm.addButton(withTitle: "Cancel")
            let response = confirm.runModal()
            if response == .alertFirstButtonReturn {
                if case .installed = tryInstallSymlink(from: usrLocalBinURL, to: helper, force: true) {
                    showInstalledAlert(at: usrLocalBinURL.path, inPathHint: nil)
                    return
                }
            } else if response == .alertSecondButtonReturn {
                installToUserLocalBin(helper: helper)
                return
            } else {
                return
            }
        case .needsPermission:
            break
        case .failed(let message):
            showErrorAlert(message)
            return
        }

        // /usr/local/bin isn't directly writable — offer ~/.local/bin/hop or a clean sudo command.
        let alert = NSAlert()
        alert.messageText = "Install the hop Command Line Tool"
        alert.informativeText = "/usr/local/bin requires administrator privileges. You can install to ~/.local/bin/hop without a password, or copy the sudo command for /usr/local/bin/hop."
        alert.addButton(withTitle: "Install to ~/.local/bin/hop")
        alert.addButton(withTitle: "Copy sudo Command")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            installToUserLocalBin(helper: helper)
        case .alertSecondButtonReturn:
            let escaped = helper.path.replacingOccurrences(of: "'", with: "'\\''")
            let cmd = "sudo mkdir -p /usr/local/bin && sudo ln -sf '\(escaped)' /usr/local/bin/hop"
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(cmd, forType: .string)
        default:
            break
        }
    }

    private enum LinkOutcome {
        case installed
        case conflict(String)
        case needsPermission
        case failed(String)
    }

    private static func tryInstallSymlink(from linkURL: URL, to helper: URL, force: Bool = false) -> LinkOutcome {
        let fm = FileManager.default
        let dir = linkURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            } catch let err as NSError {
                if isPermissionError(err) { return .needsPermission }
                return .failed(err.localizedDescription)
            }
        }

        var st = stat()
        if lstat(linkURL.path, &st) == 0 {
            let fileType = st.st_mode & S_IFMT
            if fileType == S_IFDIR {
                return .failed("A directory exists at \(linkURL.path); refusing to remove it.")
            }
            let isSymlink = fileType == S_IFLNK
            let isRegularFile = fileType == S_IFREG
            guard isSymlink || isRegularFile else {
                return .failed("Refusing to replace special file at \(linkURL.path).")
            }
            if isSymlink, let dest = try? fm.destinationOfSymbolicLink(atPath: linkURL.path),
               dest.hasSuffix("/Contents/Helpers/hop") {
                do {
                    try fm.removeItem(at: linkURL)
                } catch let err as NSError {
                    if isPermissionError(err) { return .needsPermission }
                    return .failed(err.localizedDescription)
                }
            } else if force {
                do {
                    try fm.removeItem(at: linkURL)
                } catch let err as NSError {
                    if isPermissionError(err) { return .needsPermission }
                    return .failed(err.localizedDescription)
                }
            } else {
                let desc = isSymlink ? "symlink" : "file"
                return .conflict(desc)
            }
        }

        do {
            try fm.createSymbolicLink(atPath: linkURL.path, withDestinationPath: helper.path)
            return .installed
        } catch let err as NSError {
            if isPermissionError(err) { return .needsPermission }
            return .failed(err.localizedDescription)
        }
    }

    private static func installToUserLocalBin(helper: URL) {
        switch tryInstallSymlink(from: localBinURL, to: helper, force: false) {
        case .installed:
            let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? ""
            let localDir = localBinURL.deletingLastPathComponent().path
            let inPath = pathEnv.split(separator: ":").contains { String($0) == localDir }
            let hint = inPath ? nil : "Make sure ~/.local/bin is in your PATH (e.g. export PATH=\"$HOME/.local/bin:$PATH\")."
            showInstalledAlert(at: localBinURL.path, inPathHint: hint)
        case .conflict(let existingDescription):
            let confirm = NSAlert()
            confirm.messageText = "Replace existing ~/.local/bin/hop?"
            confirm.informativeText = "~/.local/bin/hop already exists (\(existingDescription))."
            confirm.addButton(withTitle: "Replace").hasDestructiveAction = true
            confirm.addButton(withTitle: "Cancel")
            guard confirm.runModal() == .alertFirstButtonReturn else { return }
            switch tryInstallSymlink(from: localBinURL, to: helper, force: true) {
            case .installed:
                let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? ""
                let localDir = localBinURL.deletingLastPathComponent().path
                let inPath = pathEnv.split(separator: ":").contains { String($0) == localDir }
                let hint = inPath ? nil : "Make sure ~/.local/bin is in your PATH (e.g. export PATH=\"$HOME/.local/bin:$PATH\")."
                showInstalledAlert(at: localBinURL.path, inPathHint: hint)
            case .failed(let message):
                showErrorAlert(message)
            case .needsPermission, .conflict:
                showErrorAlert("Could not write symlink at \(localBinURL.path).")
            }
        case .failed(let message):
            showErrorAlert(message)
        case .needsPermission:
            showErrorAlert("Could not write symlink at \(localBinURL.path).")
        }
    }

    private static func isPermissionError(_ err: NSError) -> Bool {
        if err.domain == NSPOSIXErrorDomain {
            return err.code == Int(EACCES) || err.code == Int(EPERM) || err.code == Int(EROFS)
        }
        if err.domain == NSCocoaErrorDomain {
            return err.code == NSFileWriteNoPermissionError || err.code == NSFileWriteVolumeReadOnlyError
        }
        return false
    }

    private static func showInstalledAlert(at path: String, inPathHint: String?) {
        let alert = NSAlert()
        alert.messageText = "Command Line Tool Installed"
        var body = "Installed hop at \(path).\n\nRun `hop open https://example.com` for an isolated headless session, or `hop connect --live` to attach to Hop."
        if let inPathHint { body += "\n\n\(inPathHint)" }
        alert.informativeText = body
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private static func showErrorAlert(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Couldn’t Install Command Line Tool"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    enum SkillsStatus: Equatable {
        case notInstalled
        /// This Hop's skill is installed for these agents, and no other copy differs.
        case installed([String])
        /// These agents have a skill file that differs from this Hop's.
        case outdated([String])

        var label: String {
            switch self {
            case .notInstalled: "Installs the hop skill for Claude Code, Codex, and Antigravity."
            case .installed(let names): "Installed for \(names.formatted(.list(type: .and)))."
            case .outdated(let names): "Out of date for \(names.formatted(.list(type: .and)))."
            }
        }

        var buttonTitle: String {
            switch self {
            case .notInstalled: "Install Skills"
            case .installed: "Reinstall Skills"
            case .outdated: "Update Skills"
            }
        }
    }

    private static func agentSkillTargets(home: URL) -> [(String, URL)] {
        [
            ("Claude Code", home.appendingPathComponent(".claude/skills/hop/SKILL.md")),
            ("Codex", home.appendingPathComponent(".codex/skills/hop/SKILL.md")),
            ("Antigravity", home.appendingPathComponent(".gemini/antigravity/skills/hop/SKILL.md")),
        ]
    }

    /// A missing file isn't a problem: `hop skill install claude` installs for one agent only.
    static func agentSkillsStatus(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> SkillsStatus {
        var current: [String] = []
        var stale: [String] = []
        for (name, url) in agentSkillTargets(home: home) where FileManager.default.fileExists(atPath: url.path) {
            if (try? String(contentsOf: url, encoding: .utf8)) == AgentSkill.markdown {
                current.append(name)
            } else {
                stale.append(name)
            }
        }
        if !stale.isEmpty { return .outdated(stale) }
        return current.isEmpty ? .notInstalled : .installed(current)
    }

    static func installAgentSkills(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Result<[String], Error> {
        do {
            var installed: [String] = []
            for (name, url) in agentSkillTargets(home: home) {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try AgentSkill.markdown.write(to: url, atomically: true, encoding: .utf8)
                installed.append(name)
            }
            return .success(installed)
        } catch {
            return .failure(error)
        }
    }
}

// MARK: - Settings › Agents

struct AgentsSettings: View {
    @Environment(Browser.self) private var browser
    @State private var newDomain = ""
    @State private var cliStatus: HopCLIInstaller.Status = .notInstalled
    @State private var skillsStatus: HopCLIInstaller.SkillsStatus = .notInstalled
    @State private var skillFeedback: String?

    var body: some View {
        @Bindable var browser = browser
        let server = browser.liveAgentServer
        let activeSessions = server?.sessions ?? []

        SettingsForm {
            Section("Live Control") {
                Toggle(isOn: $browser.settings.agentEnabled) {
                    Text(SettingsItem.agentEnabled.title)
                    Text("Off by default. Lets local tools like Claude Code, Codex, and Antigravity request access over a private Unix socket. Every connection asks for your approval first.")
                }
                .settingsItem(.agentEnabled)
                if let error = server?.lastError {
                    Text("Agent server error: \(error)")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                Picker(SettingsItem.agentDefaultScope.title, selection: $browser.settings.agentDefaultScope) {
                    ForEach(AgentLiveScope.allCases) { scope in
                        Text(scope == .agentSpace ? "\(scope.label) (Recommended)" : scope.label)
                            .tag(scope)
                    }
                }
                .disabled(!browser.settings.agentEnabled)
                .settingsItem(.agentDefaultScope)
                Toggle(isOn: $browser.settings.agentAllowEval) {
                    Text(SettingsItem.agentAllowEval.title)
                    Text("Off by default. You can still allow or deny eval per session when an agent connects.")
                }
                .disabled(!browser.settings.agentEnabled)
                .settingsItem(.agentAllowEval)
            }

            Section {
                if activeSessions.isEmpty {
                    Text(browser.settings.agentEnabled ? "No agents connected." : "Turn on live control above to accept local connections.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(activeSessions) { session in
                        HStack(spacing: 10) {
                            Circle()
                                .fill(session.paused ? Color.orange : Color.purple)
                                .frame(width: 8, height: 8)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(session.clientName).fontWeight(.medium)
                                    if session.paused {
                                        Text("Paused")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(Color.orange.opacity(0.18), in: .capsule)
                                            .foregroundStyle(.orange)
                                    }
                                    if session.readOnly {
                                        Text("Read-only")
                                            .font(.caption2)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(.secondary.opacity(0.15), in: .capsule)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Text(sessionSubtitle(session))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button(session.paused ? "Resume" : "Pause") {
                                if session.paused {
                                    server?.resume(sessionID: session.id)
                                } else {
                                    server?.pause(sessionID: session.id)
                                }
                            }
                            Button("Stop", role: .destructive) {
                                server?.stop(sessionID: session.id)
                            }
                        }
                    }
                    if activeSessions.count > 1 {
                        Button("Stop All Sessions", role: .destructive) {
                            server?.stopAll()
                        }
                    }
                }
            } header: {
                Text("Active Sessions")
            } footer: {
                Text("Session tokens live only in memory and are revoked automatically when Hop quits or when live control is turned off.")
                    .foregroundStyle(.secondary)
            }

            Section {
                HStack {
                    TextField("Add domain (e.g. bank.com)", text: $newDomain)
                        .onSubmit { addBlockedDomain() }
                    Button("Add") { addBlockedDomain() }
                        .disabled(normalizedDomainInput(newDomain).isEmpty)
                }
                .settingsItem(.agentDeniedDomains)
                if browser.settings.agentDeniedDomains.isEmpty {
                    Text("No custom blocked domains.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(browser.settings.agentDeniedDomains, id: \.self) { domain in
                        HStack {
                            Text(domain)
                            Spacer()
                            Button(role: .destructive) {
                                browser.settings.agentDeniedDomains.removeAll { $0 == domain }
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            } header: {
                Text(SettingsItem.agentDeniedDomains.title)
            } footer: {
                Text("Live agents can never navigate to these domains or their subdomains. Private windows, saved passwords, and passkeys are always inaccessible.")
                    .foregroundStyle(.secondary)
            }

            Section(SettingsItem.agentCLI.title) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("hop CLI")
                        Text(cliStatus.label)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(cliStatus == .notInstalled ? "Install Command Line Tool…" : "Reinstall…") {
                        HopCLIInstaller.installInteractive()
                        cliStatus = HopCLIInstaller.status()
                    }
                    .disabled(cliStatus == .unbundled || cliStatus == .translocated)
                }
                .settingsItem(.agentCLI)
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(SettingsItem.agentSkills.title)
                        Text(skillFeedback ?? skillsStatus.label)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(skillsStatus.buttonTitle) {
                        switch HopCLIInstaller.installAgentSkills() {
                        case .success(let names):
                            // The time changes the caption, so a second click shows too.
                            let time = Date.now.formatted(date: .omitted, time: .standard)
                            skillFeedback = "Installed for \(names.formatted(.list(type: .and))) at \(time)."
                        case .failure(let error):
                            skillFeedback = "Failed: \(error.localizedDescription)"
                        }
                        skillsStatus = HopCLIInstaller.agentSkillsStatus()
                    }
                }
                .settingsItem(.agentSkills)
            }
        }
        .onAppear {
            cliStatus = HopCLIInstaller.status()
            skillsStatus = HopCLIInstaller.agentSkillsStatus()
            skillFeedback = nil
        }
    }

    private func sessionSubtitle(_ session: LiveSessionRecord) -> String {
        var parts: [String] = []
        if let spaceName = session.spaceName {
            parts.append("\(session.scope.label): \(spaceName)")
        } else {
            parts.append(session.scope.label)
        }
        if session.allowEval { parts.append("JS eval") }
        if session.debug { parts.append("Debug") }
        return parts.joined(separator: " · ")
    }

    private func normalizedDomainInput(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let url = URL(string: s.contains("://") ? s : "https://\(s)"), let host = url.host() {
            s = host.lowercased()
        }
        if s.hasPrefix("*.") { s = String(s.dropFirst(2)) }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "./"))
        return s
    }

    private func addBlockedDomain() {
        let domain = normalizedDomainInput(newDomain)
        guard !domain.isEmpty else { return }
        if !browser.settings.agentDeniedDomains.contains(domain) {
            browser.settings.agentDeniedDomains.append(domain)
            browser.settings.agentDeniedDomains.sort()
        }
        newDomain = ""
    }
}

// MARK: - Live Connection Consent Sheet

struct AgentConsentSheet: View {
    let approval: PendingAgentApproval
    let onDecision: (AgentApprovalDecision) -> Void

    @State private var scope: AgentLiveScope
    @State private var readOnly: Bool
    @State private var allowEval: Bool
    @State private var allowFiles: Bool = false
    @State private var debug: Bool = false
    /// Short arming delay so a stray click or keystroke can never approve immediately.
    @State private var allowArmed: Bool = false

    init(approval: PendingAgentApproval, onDecision: @escaping (AgentApprovalDecision) -> Void) {
        self.approval = approval
        self.onDecision = onDecision
        // Always start at the safest defaults; requester escalations are displayed as text below.
        _scope = State(initialValue: approval.initialScope)
        _readOnly = State(initialValue: approval.requestedReadOnly)
        _allowEval = State(initialValue: approval.initialAllowEval)
    }

    private var requestedExtras: [String] {
        var extras: [String] = []
        if approval.requestedScope != approval.initialScope {
            extras.append("Scope: \(approval.requestedScope.label)")
        }
        if approval.requestedAllowEval && !approval.initialAllowEval {
            extras.append("JavaScript eval")
        }
        if approval.requestedDebug {
            extras.append("Console & network capture")
        }
        return extras
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "sparkles")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(Color.purple.gradient, in: .rect(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    Text("Allow a local process to control Hop?")
                        .font(.headline)
                    Text("Caller (unverified process name): \(approval.peerDisplayName)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text(approval.ancestrySummary)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    if let requested = approval.requestedClientLabel, requested != approval.peerDisplayName {
                        Text("Reported client name: \(requested)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if !requestedExtras.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("Also requested (not enabled by default): \(requestedExtras.joined(separator: ", ")).")
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12), in: .rect(cornerRadius: 8))
            }

            Form {
                Picker("Access scope", selection: $scope) {
                    Text("Agent Space (Isolated — Recommended)").tag(AgentLiveScope.agentSpace)
                    Text("This Space (“\(approval.currentSpaceName)”)").tag(AgentLiveScope.currentSpace)
                    Text("All non-Private Spaces").tag(AgentLiveScope.allSpaces)
                }
                Toggle("Read-only (inspect pages without clicking or typing)", isOn: $readOnly)
                Toggle("Allow JavaScript evaluation (eval)", isOn: $allowEval)
                    .disabled(readOnly)
                Toggle("Allow console, network & WebMCP capture on agent tabs", isOn: $debug)
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)

            if !approval.requestedAllowFiles.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Allow local file access to requested folders:", isOn: $allowFiles)
                        .font(.callout.weight(.medium))
                    ForEach(approval.requestedAllowFiles, id: \.self) { folder in
                        Text(folder)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12), in: .rect(cornerRadius: 8))
            }

            Text("Private windows, saved passwords, and passkeys are never accessible. You can pause or stop this session at any time.")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    let remaining = max(0, Int(ceil(approval.expiresAt.timeIntervalSince(ctx.date))))
                    Text("Expires in \(remaining)s")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer()
                Button("Deny") {
                    onDecision(.denied)
                }
                .keyboardShortcut(.cancelAction)
                // Intentionally NOT `.defaultAction` so Return can never approve a connection by accident.
                Button("Allow") {
                    onDecision(AgentApprovalDecision(
                        approved: true,
                        scope: scope,
                        readOnly: readOnly,
                        allowEval: readOnly ? false : allowEval,
                        allowFiles: allowFiles,
                        debug: debug
                    ))
                }
                .buttonStyle(.borderedProminent)
                .disabled(!allowArmed)
            }
        }
        .padding(20)
        .frame(width: 460)
        .task(id: approval.id) {
            allowArmed = false
            try? await Task.sleep(for: .milliseconds(1200))
            allowArmed = true
        }
    }
}

// MARK: - In-Tab Takeover Banner

struct AgentTakeoverBanner: View {
    @Environment(Browser.self) private var browser
    let session: LiveSessionRecord
    /// How tall it is, for what goes under it.
    static let height: CGFloat = 36

    var body: some View {
        let tint = session.paused ? Color.orange : Color.purple
        HStack(spacing: 8) {
            Image(systemName: session.paused ? "pause.fill" : "sparkles")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(tint.gradient, in: .circle)
            Text(session.paused
                 ? "\(session.clientName) is paused — you have control"
                 : "\(session.clientName) is controlling this tab")
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
            if session.readOnly {
                Text("Read-only")
                    .font(.system(size: 10.5, weight: .medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.secondary.opacity(0.16), in: .capsule)
                    .foregroundStyle(.secondary)
            }
            Group {
                if session.paused {
                    Button("Resume") {
                        browser.liveAgentServer?.resume(sessionID: session.id)
                    }
                    .buttonStyle(.glassProminent)
                } else {
                    Button("Pause for me") {
                        browser.liveAgentServer?.pause(sessionID: session.id)
                    }
                    .buttonStyle(.glass)
                }
                Button("Stop") {
                    browser.liveAgentServer?.stop(sessionID: session.id)
                }
                .buttonStyle(.glass)
                .foregroundStyle(.red)
            }
            .controlSize(.small)
        }
        .padding(.leading, 7)
        .padding(.trailing, 6)
        .frame(height: Self.height)
        .glassEffect(.regular.tint(Color(nsColor: .windowBackgroundColor).opacity(0.72)), in: .capsule)
        .shadow(color: .black.opacity(0.14), radius: 14, y: 4)
        .padding(.horizontal, 10)
        .padding(.top, 10)
        .transition(Motion.reduced ? .opacity : .move(edge: .top).combined(with: .opacity))
    }
}

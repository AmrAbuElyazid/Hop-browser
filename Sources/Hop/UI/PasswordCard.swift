import SwiftUI

/// The card over the page that offers a saved password, or to save one.
struct PasswordCard: View {
    @Environment(Browser.self) private var browser
    let offer: PasswordOffer

    var body: some View {
        let tint = browser.currentSpace.tint.color
        switch offer {
        case .fill(let host, let accounts):
            NoticeCard(icon: .symbol("key.fill", tint), title: "Sign in to \(host)",
                       detail: accounts.count == 1 ? "With your saved password" : "Choose a saved account",
                       onClose: { browser.dismissPasswordOffer() }) {
                VStack(spacing: 2) {
                    ForEach(accounts.prefix(4)) { account in
                        AccountRow(account: account, tint: tint) { browser.fill(account) }
                    }
                    if accounts.count > 4 {
                        Menu("\(accounts.count - 4) More") {
                            ForEach(accounts.dropFirst(4)) { account in
                                Button(account.username.isEmpty ? "(no name)" : account.username) { browser.fill(account) }
                            }
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, 8)
                        .padding(.top, 2)
                    }
                }
            }
        case .save(let credential, _, let update):
            let failed = browser.passwordSaveFailed
            let who = credential.username.isEmpty ? credential.host : "\(credential.username) · \(credential.host)"
            NoticeCard(icon: .symbol("key.fill", tint), title: update ? "Update saved password?" : "Save password?",
                       detail: failed ? "Couldn’t save it to the Keychain." : who, failed: failed) {
                HStack(spacing: 8) {
                    if !update {
                        Button("Never for This Site") { browser.neverSavePasswords() }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Button("Not Now") { browser.dismissPasswordOffer() }
                        .buttonStyle(.glass)
                    Button(failed ? "Try Again" : update ? "Update" : "Save") { browser.savePassword() }
                        .buttonStyle(.glassProminent)
                        .testLabel("save-password")
                }
            }
        }
    }
}

/// A saved account in the fill card: click to fill the form with it.
private struct AccountRow: View {
    let account: Credential
    let tint: Color
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let name = account.username.isEmpty ? "(no name)" : account.username
        Button(action: action) {
            HStack(spacing: 9) {
                Text(String(name.first.map { String($0).uppercased() } ?? "?"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 22, height: 22)
                    .background(tint.opacity(0.16), in: .circle)
                Text(name)
                    .font(.system(size: 13))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                Image(systemName: "arrow.right")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                    .opacity(hovering ? 1 : 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(hovering ? 0.08 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableIconStyle(scale: Motion.Give.row))
        .onHover { hovering = $0 }
        .help("Fill in \(name)")
        .testLabel("fill:" + account.username)
    }
}

/// Settings › Passwords: the saved sign-ins. Showing or copying a password
/// asks for Touch ID or the Mac's password first.
struct PasswordsSettings: View {
    @State private var accounts: [Credential] = []
    @State private var search = ""
    @State private var shown: [String: String] = [:]
    @State private var deleting: Credential?

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        let list = query.isEmpty ? accounts : accounts.filter {
            $0.host.contains(query) || $0.username.lowercased().contains(query)
        }
        SettingsForm {
            Section {
                TextField("Search", text: $search)
                if list.isEmpty {
                    Text(accounts.isEmpty ? "No saved passwords yet. Hop offers to save one when you sign in to a site."
                                          : "Nothing matches.")
                        .foregroundStyle(.secondary)
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(list) { account in
                            accountRow(account)
                                .padding(.vertical, 10)
                            if account.id != list.last?.id { Divider().opacity(0.55) }
                        }
                    }
                }
            } footer: {
                Text("Kept in your login Keychain, readable only by Hop. Nothing leaves this Mac.")
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear { accounts = Passwords.all() }
        .confirmationDialog("Delete the password for \(deleting?.host ?? "")?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Delete", role: .destructive) {
                if let deleting {
                    Passwords.delete(deleting)
                    shown[deleting.id] = nil
                    accounts = Passwords.all()
                }
            }
        }
    }

    private func accountRow(_ account: Credential) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(account.host)
                Text(account.username.isEmpty ? "(no name)" : account.username)
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let password = shown[account.id] {
                Text(password).font(.system(.body, design: .monospaced)).textSelection(.enabled)
            }
            Button(shown[account.id] == nil ? "Show" : "Hide") { toggle(account) }
                .buttonStyle(.borderless)
            Button { copy(account) } label: { Image(systemName: "doc.on.doc") }
                .buttonStyle(.borderless).help("Copy Password")
            Button(role: .destructive) { deleting = account } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless)
        }
    }

    private func toggle(_ account: Credential) {
        if shown[account.id] != nil { shown[account.id] = nil; return }
        Task {
            guard await Passwords.confirmOwner(reason: "show the password for \(account.host)") else { return }
            shown[account.id] = Passwords.password(for: account)
        }
    }

    private func copy(_ account: Credential) {
        Task {
            guard await Passwords.confirmOwner(reason: "copy the password for \(account.host)"),
                  let password = Passwords.password(for: account) else { return }
            // Marked as a secret that won't last, so clipboard managers and
            // Universal Clipboard leave it alone.
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(password, forType: .string)
            pasteboard.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
            pasteboard.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        }
    }
}

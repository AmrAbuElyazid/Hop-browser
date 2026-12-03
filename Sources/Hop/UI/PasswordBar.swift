import SwiftUI

/// The bar over the page that offers a saved password, or to save one.
struct PasswordBar: View {
    @Environment(Browser.self) private var browser
    let offer: PasswordOffer

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "key.fill").foregroundStyle(.secondary)
            switch offer {
            case .fill(let host, let accounts):
                Text("Sign in to \(host) as").lineLimit(1)
                ForEach(accounts.prefix(3)) { account in
                    Button(account.username.isEmpty ? "(no name)" : account.username) { browser.fill(account) }
                        .buttonStyle(.glass)
                        .testLabel("fill:" + account.username)
                }
                if accounts.count > 3 {
                    Menu("More") {
                        ForEach(accounts.dropFirst(3)) { account in
                            Button(account.username.isEmpty ? "(no name)" : account.username) { browser.fill(account) }
                        }
                    }
                    .fixedSize()
                }
                Spacer(minLength: 0)
                RowButton(symbol: "xmark", help: "Not Now") { browser.dismissPasswordOffer() }
            case .save(let credential, _, let update):
                if browser.passwordSaveFailed {
                    Text("Couldn’t save it to the Keychain. Try again?")
                        .foregroundStyle(.red)
                        .lineLimit(1)
                } else {
                    Text(update ? "Update the saved password for \(credential.host)?" : "Save your password for \(credential.host)?")
                        .lineLimit(1)
                }
                if !credential.username.isEmpty {
                    Text(credential.username).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                if !update {
                    Button("Never for This Site") { browser.neverSavePasswords() }
                        .buttonStyle(.borderless)
                }
                Button("Not Now") { browser.dismissPasswordOffer() }
                    .buttonStyle(.borderless)
                Button(update ? "Update" : "Save") { browser.savePassword() }
                    .buttonStyle(.glassProminent)
                    .testLabel("save-password")
            }
        }
        .font(.system(size: 12.5))
        .padding(.horizontal, 14)
        .frame(height: 40)
        .glassEffect(.regular, in: .rect(cornerRadius: 12))
        .padding(10)
        .transition(.move(edge: .top).combined(with: .opacity))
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
        Form {
            Section {
                TextField("Search", text: $search)
                if list.isEmpty {
                    Text(accounts.isEmpty ? "No saved passwords yet. Hop offers to save one when you sign in to a site."
                                          : "Nothing matches.")
                        .foregroundStyle(.secondary)
                }
                ForEach(list) { account in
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
            } footer: {
                Text("Kept in your login Keychain, readable only by Hop. Nothing leaves this Mac.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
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

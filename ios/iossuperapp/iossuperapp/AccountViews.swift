import SwiftUI

/// The signed-out screen: the accounts set up on this iPhone, each kept with its own workspace and PIN, plus adding one.
/// Opening an account signs in with WorkOS and then asks for that account's PIN. Removing one erases only its data,
/// after a confirmation that names it.
struct AccountPickerView: View {
    let coordinator: RootCoordinator
    @State private var erasing: RememberedAccountSummary?
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 20) {
            Text("iOS Super App").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
            if coordinator.rememberedAccounts.isEmpty {
                Text("Sign in to prepare this iPhone.")
                Button("Sign in or create account") { Task { await coordinator.signIn() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(coordinator.erasingAccountID != nil)
            } else {
                Text("Choose an account on this iPhone.")
                ForEach(coordinator.rememberedAccounts) { account in
                    HStack {
                        Button {
                            Task { await coordinator.signIn(expecting: account) }
                        } label: {
                            VStack(alignment: .leading) {
                                Text(account.label).font(.headline).lineLimit(1).truncationMode(.middle)
                                Text("Added \(Date(timeIntervalSince1970: Double(account.createdAtMilliseconds) / 1_000), format: .dateTime.day().month().year())")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .accessibilityIdentifier("accountOpen.\(account.workspaceID)")
                        .disabled(coordinator.erasingAccountID != nil)
                        if coordinator.erasingAccountID == account.accountID {
                            ProgressView().accessibilityLabel("Erasing \(account.label)")
                        } else {
                            // Only one erase runs at a time; the coordinator ignores another meanwhile.
                            Button(role: .destructive) { erasing = account } label: { Image(systemName: "xmark.circle") }
                                .accessibilityLabel("Remove \(account.label) from this iPhone")
                                .accessibilityIdentifier("accountErase.\(account.workspaceID)")
                                .disabled(coordinator.erasingAccountID != nil)
                        }
                    }
                    .padding(12)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
                }
                Button("Add another account") { Task { await coordinator.signIn() } }
                    .accessibilityIdentifier("accountAdd")
                    .disabled(coordinator.erasingAccountID != nil)
            }
            if let problem { Text(problem).font(.footnote).foregroundStyle(.red) }
        }
        .frame(maxWidth: 420)
        .task { await coordinator.loadRememberedAccounts() }
        .alert(
            "Erase \(erasing?.label ?? "this account") from this iPhone?",
            isPresented: Binding(get: { erasing != nil }, set: { if !$0 { erasing = nil } }),
            presenting: erasing
        ) { account in
            Button("Erase", role: .destructive) {
                Task {
                    do {
                        try await coordinator.eraseRememberedAccount(account)
                        problem = nil
                    } catch {
                        problem = "Could not erase that account. Nothing else was changed."
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { account in
            Text("This deletes \(account.label)'s workspace, module data, notifications, and PIN from this iPhone. Other accounts are not touched. There is no backup, and it can't be undone.")
        }
    }
}

/// Settings' sign-out: keep this account's data on the iPhone (the PIN stays), or erase it after a second confirmation
/// that names the account.
struct SignOutSection: View {
    let coordinator: RootCoordinator
    let accountLabel: String
    @State private var choosing = false
    @State private var confirmingErase = false

    var body: some View {
        Section {
            Button("Sign out…", role: .destructive) { choosing = true }
                .accessibilityIdentifier("settingsSignOut")
        } footer: {
            Text("Signed in as \(accountLabel).")
        }
        .alert("Sign out of \(accountLabel)?", isPresented: $choosing) {
            Button("Sign out, keep data on this iPhone") { Task { await coordinator.signOut(eraseData: false) } }
            Button("Sign out and erase this account's data…", role: .destructive) { confirmingErase = true }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Keeping the data means signing in again as this account asks for your current PIN.")
        }
        .alert("Erase \(accountLabel) from this iPhone?", isPresented: $confirmingErase) {
            Button("Erase and sign out", role: .destructive) { Task { await coordinator.signOut(eraseData: true) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes this account's workspace, module data, notifications, and PIN from this iPhone. Other accounts are not touched. There is no backup, and it can't be undone.")
        }
    }
}

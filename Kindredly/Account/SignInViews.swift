import SwiftUI
import UIKit

/// Email registration, sign-in, confirmation, and password recovery.
struct EmailSignIn: View {
    private enum Purpose: String, CaseIterable { case signIn = "Sign in", create = "Create account" }

    @Environment(KindredStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var purpose = Purpose.signIn
    @State private var email = ""
    @State private var password = ""
    @State private var code = ""
    @State private var notice: String?
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Form {
                if case let .confirmEmail(address) = store.signInStep { confirmation(address) } else { credentials }
                if let notice { Text(notice).font(.footnote).foregroundStyle(.secondary) }
                if let failure { Text(failure).font(.footnote).foregroundStyle(.red) }
                if store.busy { ProgressView("One moment…") }
            }
            .navigationTitle(store.signInStep == nil ? purpose.rawValue : "Confirm your email")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { kindredClose { store.signInStep = nil; dismiss() } }
            .interactiveDismissDisabled(store.busy)
            .onChange(of: store.mode) { _, mode in if mode != nil { dismiss() } }
        }
    }

    @ViewBuilder
    private var credentials: some View {
        Section {
            Picker("Purpose", selection: $purpose) {
                ForEach(Purpose.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
            TextField("Email", text: $email)
                .textContentType(.emailAddress).keyboardType(.emailAddress)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            SecureField("Password", text: $password).textContentType(purpose == .create ? .newPassword : .password)
            if purpose == .create { Text("Use at least 10 characters with letters and numbers.").font(.footnote).foregroundStyle(.secondary) }
        }
        Section {
            Button(purpose.rawValue) {
                run { purpose == .create ? await store.signUp(email: email, password: password) : await store.signIn(email: email, password: password) }
            }.disabled(store.busy || !email.contains("@") || password.count < (purpose == .create ? 10 : 1))
            if purpose == .signIn {
                Button("Forgot password") {
                    run {
                        // The same words appear whether or not the address has an account.
                        if await store.sendPasswordReset(to: email) { notice = "If that address has an account, a reset link is on its way. Open it on this device." }
                        return true
                    }
                }.disabled(store.busy || !email.contains("@"))
            }
        }
    }

    @ViewBuilder
    private func confirmation(_ address: String) -> some View {
        Section {
            Text("We sent a confirmation to \(address). Open the link on this device, or enter the code if the email includes one.").font(.subheadline)
            TextField("Code", text: $code).keyboardType(.numberPad).textContentType(.oneTimeCode)
        }
        Section {
            Button("Confirm") { run { await store.confirm(email: address, code: code) } }.disabled(store.busy || code.cleaned.count < 6)
            Button("Send again") {
                run {
                    if await store.resendConfirmation(to: address) { notice = "Another email is on its way." }
                    return true
                }
            }.disabled(store.busy)
        }
    }

    private func run(_ work: @escaping () async -> Bool) {
        failure = nil
        notice = nil
        Task {
            _ = await work()
            // Show the problem beside the form. The main window's alert can't appear over this one.
            failure = store.error
            store.error = nil
        }
    }
}

/// Sets a new password after a recovery link, or changes it from Settings.
struct PasswordEditor: View {
    @Environment(KindredStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    var recovering = false
    @State private var password = ""
    @State private var repeated = ""
    @State private var code = ""
    @State private var needsCode = false
    @State private var working = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("New password", text: $password).textContentType(.newPassword)
                    SecureField("Repeat new password", text: $repeated).textContentType(.newPassword)
                    Text("Use at least 10 characters with letters and numbers.").font(.footnote).foregroundStyle(.secondary)
                }
                if needsCode {
                    Section {
                        Text("For your security, enter the code we just emailed you.").font(.subheadline)
                        TextField("Code", text: $code).keyboardType(.numberPad).textContentType(.oneTimeCode)
                    }
                }
                Button("Save password") { Task { await save() } }
                    .disabled(working || password.count < 10 || password != repeated || (needsCode && code.cleaned.isEmpty))
                if working { ProgressView("Saving…") }
                if let message { Text(message).font(.footnote).foregroundStyle(.red) }
            }
            .navigationTitle(recovering ? "Choose a new password" : "Password")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { kindredClose { store.signInStep = nil; dismiss() } }
        }
    }

    private func save() async {
        working = true
        message = nil
        defer { working = false }
        do {
            if try await store.changePassword(password, code: needsCode ? code : nil) { dismiss() } else { needsCode = true }
        } catch is CancellationError {
        } catch { message = error.localizedDescription }
    }
}

private struct SignedInDevice: Decodable, Identifiable {
    let id: UUID
    let agent: String
    let createdAt: Date
    let lastUsed: Date
    let current: Bool

    var name: String {
        let known = [("iPad", "iPad"), ("iPhone", "iPhone"), ("Mac", "Mac"), ("Kindredly", "Kindredly app")]
        return known.first { agent.localizedCaseInsensitiveContains($0.0) }?.1 ?? "Signed-in device"
    }
}

/// Lists this account's sessions and ends the ones the person no longer wants.
struct SessionsScreen: View {
    private struct Response: Decodable { let sessions: [SignedInDevice] }

    @Environment(KindredStore.self) private var store
    @State private var sessions: [SignedInDevice] = []
    @State private var loading = true
    @State private var failure: String?
    @State private var ending: SignedInDevice?
    @State private var endingOthers = false

    var body: some View {
        List {
            if loading && sessions.isEmpty { ProgressView("Loading…") }
            if let failure {
                Text(failure).foregroundStyle(.secondary)
                Button("Try again") { Task { await request(["action": .string("list")]) } }
            }
            ForEach(sessions) { session in
                VStack(alignment: .leading, spacing: 5) {
                    Text(session.current ? "This device" : session.name).font(.headline)
                    Text("Signed in \(session.createdAt.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                    if !session.current { Button("Sign out this device", role: .destructive) { ending = session }.font(.subheadline) }
                }.padding(.vertical, 4)
            }
            if sessions.contains(where: { !$0.current }) {
                Button("Sign out all other devices", role: .destructive) { endingOthers = true }
            }
        }
        .navigationTitle("Signed-in devices")
        .navigationBarTitleDisplayMode(.inline)
        .task { await request(["action": .string("list")]) }
        .refreshable { await request(["action": .string("list")]) }
        .confirmationDialog("Sign out this device?", isPresented: Binding(get: { ending != nil }, set: { if !$0 { ending = nil } })) {
            Button("Sign out", role: .destructive) {
                guard let id = ending?.id else { return }
                Task { await request(["action": .string("revoke"), "id": .id(id)]) }
            }
        }
        .confirmationDialog("Sign out all other devices?", isPresented: $endingOthers) {
            Button("Sign out other devices", role: .destructive) { Task { await request(["action": .string("revokeOthers")]) } }
        }
    }

    private func request(_ body: [String: JSONValue]) async {
        guard let api = store.connected?.api else { return }
        loading = true
        defer { loading = false }
        do {
            let response: Response = try await api.send("account/sessions", body)
            sessions = response.sessions
            failure = nil
        } catch is CancellationError {
        } catch { failure = error.localizedDescription }
    }
}

import Foundation
import Observation
import Supabase
import UniformTypeIdentifiers

@Observable
@MainActor
final class KindredStore {
    enum Mode: String {
        case preview = "Local preview"
        case connected = "Kindredly account"
    }

    /// Sign-in steps that need something from the person before an account can open.
    enum SignInStep: Equatable {
        case confirmEmail(String)
        case newPassword
    }

    private(set) var mode: Mode?
    private(set) var envelope: WorkspaceEnvelope?
    private(set) var busy = false
    private(set) var connected: ConnectedSession?
    private(set) var accounts: [KnownAccount] = []
    private(set) var email: String?
    private(set) var usesPassword = false
    private(set) var usesApple = false
    /// The Apple account linked to this Kindredly account, used to confirm identity on this device.
    private(set) var appleUser: String?
    var signInStep: SignInStep?
    var error: String?

    @ObservationIgnored let vault: AccountVault
    @ObservationIgnored let configuration: BackendConfiguration?
    @ObservationIgnored private(set) var files: WorkspaceFiles?
    @ObservationIgnored private var sessionID = UUID()
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var signInClient: SupabaseClient?
    @ObservationIgnored private var deviceToken: String?

    init(vault: AccountVault, configuration: BackendConfiguration?) {
        self.vault = vault
        self.configuration = configuration
        accounts = vault.accounts
    }

    var workspace: Workspace {
        guard let envelope else { preconditionFailure("Open a workspace before accessing its data.") }
        return envelope.workspace
    }
    var me: UUID { workspace.account }
    var profile: Person { workspace.person(me) ?? Person(id: me, name: "Kindredly member", handle: "") }

    var syncStatus: String {
        guard let connected else { return mode?.rawValue ?? "" }
        if connected.offline { return connected.waiting > 0 ? "Offline · \(connected.waiting) waiting to send" : "Offline · showing saved content" }
        if !connected.uploads.isEmpty { return "Uploading…" }
        if connected.waiting > 0 { return "Sending changes…" }
        return "Up to date"
    }

    func present(_ error: Error) {
        guard !(error is CancellationError) else { return }
        self.error = error.localizedDescription
    }

    // MARK: Opening

    func preview() {
        do {
            let files = WorkspaceFiles(key: "preview")
            let value = try files.load() ?? WorkspaceEnvelope(workspace: PreviewWorkspace.make())
            try files.save(value)
            install(value, files: files, session: nil, mode: .preview)
        } catch { present(error) }
    }

    func restore() async {
        guard mode == nil, !busy, let configuration, let account = vault.active else { return }
        await open(account, client: vault.client(for: account.slot, configuration: configuration))
    }

    private func requireConfiguration() throws -> BackendConfiguration {
        guard let configuration else { throw KindredError("This build isn’t connected to a Kindredly server. Open the local preview instead.") }
        return configuration
    }

    /// The client used until a sign-in finishes. It survives a relaunch, so an emailed link can complete it.
    private func pendingClient() throws -> SupabaseClient {
        if let signInClient { return signInClient }
        let client = vault.client(for: vault.signInSlot, configuration: try requireConfiguration())
        signInClient = client
        return client
    }

    /// Runs one sign-in request with a shared busy state and readable errors.
    @discardableResult
    private func authenticate(_ work: (SupabaseClient) async throws -> Session?) async -> Bool {
        guard !busy else { return false }
        busy = true
        var session: Session?
        do { session = try await work(try pendingClient()) }
        catch {
            busy = false
            present(AuthenticationMessage.readable(error))
            return false
        }
        busy = false
        guard let session else { return true }
        return await finishSignIn(session)
    }

    private func finishSignIn(_ session: Session) async -> Bool {
        do {
            let client = try pendingClient()
            try vault.adopt(id: session.user.id, email: session.user.email)
            signInClient = nil
            accounts = vault.accounts
            guard let account = vault.active else { return false }
            await open(account, client: client)
            return mode == .connected
        } catch {
            present(error)
            return false
        }
    }

    func signIn(appleToken: String, nonce: String, name: String) async {
        let finished = await authenticate {
            try await $0.auth.signInWithIdToken(credentials: OpenIDConnectCredentials(provider: .apple, idToken: appleToken, nonce: nonce))
        }
        // Apple shares the person's name only once, so it is offered as the starting display name.
        if finished, !name.isEmpty, mode == .connected, !workspace.onboardingComplete, profile.name.isEmpty {
            adopt { data in
                if let index = data.people.firstIndex(where: { $0.id == data.account }) { data.people[index].name = String(name.prefix(40)) }
            }
        }
    }

    func signIn(email: String, password: String) async -> Bool {
        await authenticate { try await $0.auth.signIn(email: email.cleaned, password: password) }
    }

    func signUp(email: String, password: String) async -> Bool {
        let address = email.cleaned
        return await authenticate {
            let response = try await $0.auth.signUp(email: address, password: password, redirectTo: BackendConfiguration.callback)
            if let session = response.session { return session }
            signInStep = .confirmEmail(address)
            return nil
        }
    }

    func confirm(email: String, code: String) async -> Bool {
        let finished = await authenticate { try await $0.auth.verifyOTP(email: email, token: code.cleaned, type: .signup).session }
        if finished { signInStep = nil }
        return finished
    }

    func resendConfirmation(to email: String) async -> Bool {
        await authenticate {
            try await $0.auth.resend(email: email, type: .signup, emailRedirectTo: BackendConfiguration.callback)
            return nil
        }
    }

    func sendPasswordReset(to email: String) async -> Bool {
        await authenticate {
            try await $0.auth.resetPasswordForEmail(email.cleaned, redirectTo: URL(string: "kindredly://auth-callback?flow=recovery"))
            return nil
        }
    }

    /// Completes a confirmation or password-reset link that opened the app.
    func openAuthenticationLink(_ url: URL) async {
        let recovering = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains { $0.name == "flow" && $0.value == "recovery" } == true
        if mode != nil { leaveWorkspace() }
        if await authenticate({ try await $0.auth.session(from: url) }) { signInStep = recovering ? .newPassword : nil }
    }

    /// Changes the password. Returns false when the server first needs the code it just emailed.
    func changePassword(_ password: String, code: String?) async throws -> Bool {
        guard let client = connected?.api.client else { throw KindredError("Sign in before changing your password.") }
        do {
            _ = try await client.auth.update(user: UserAttributes(password: password, nonce: code?.cleaned.isEmpty == false ? code?.cleaned : nil))
            usesPassword = true
            signInStep = nil
            return true
        } catch let failure as AuthError where failure.errorCode.rawValue == "reauthentication_needed" && code == nil {
            try await client.auth.reauthenticate()
            return false
        } catch { throw AuthenticationMessage.readable(error) }
    }

    private func open(_ account: KnownAccount, client: SupabaseClient) async {
        guard !busy, let configuration else { return }
        busy = true
        defer { busy = false }
        do {
            let files = WorkspaceFiles(key: "account-" + account.id.uuidString.lowercased())
            let cached = try? files.load()
            var value = cached ?? WorkspaceEnvelope(workspace: Workspace(account: account.id, people: [Person(id: account.id, name: "", handle: "")]))
            value.workspace.trimCache()
            let session = try ConnectedSession(api: KindredAPI(configuration: configuration, client: client), account: account.id, files: files)
            try files.save(value)
            install(value, files: files, session: session, mode: .connected)
            let identities = client.auth.currentUser?.identities ?? []
            email = account.email
            let appleIdentity = identities.first { $0.provider == "apple" }
            usesApple = appleIdentity != nil
            appleUser = appleIdentity?.identityData?["sub"]?.stringValue
            usesPassword = identities.contains { $0.provider == "email" }
            let ready = await session.load(.bootstrap)
            guard connected === session else { return }
            if !ready && cached == nil {
                // Without a first response there is nothing to show, so return to sign-in and keep the session for a retry.
                let reason = session.state(.bootstrap).failure
                close()
                error = reason ?? "Kindredly couldn’t open your account. Try again."
                return
            }
            session.startListening()
            registerDevice(token: nil)
            await session.flush()
        } catch { present(error) }
    }

    private func install(_ value: WorkspaceEnvelope, files: WorkspaceFiles, session: ConnectedSession?, mode: Mode) {
        close()
        sessionID = UUID()
        envelope = value
        self.files = files
        self.mode = mode
        connected = session
        session?.host = self
        var keep = value.workspace.referencedMedia
        if let outbox = session?.outbox { keep += outbox.uploads }
        files.pruneLocalMedia(keeping: keep)
    }

    /// Closes the visible workspace without changing which accounts are signed in.
    private func close() {
        saveNow()
        connected?.close()
        connected = nil
        sessionID = UUID()
        mode = nil
        envelope = nil
        files = nil
        email = nil
        (usesApple, usesPassword, appleUser) = (false, false, nil)
    }

    /// Returns to the welcome screen. The account stays on this device and can be opened again.
    func leaveWorkspace() {
        if mode == .connected { try? vault.activate(nil) }
        close()
        accounts = vault.accounts
    }

    func switchAccount(to id: UUID) async {
        guard let configuration, let account = vault.accounts.first(where: { $0.id == id }) else { return }
        close()
        do { try vault.activate(id) } catch { return present(error) }
        await open(account, client: vault.client(for: account.slot, configuration: configuration))
    }

    /// Ends this device's session and removes the account's cached data. Unsent work is kept for the next sign-in.
    func signOut() async {
        guard mode == .connected, let connected, let files else { return leaveWorkspace() }
        busy = true
        await connected.flush()
        _ = try? await connected.commit([RemoteOperation("device.delete", ["id": .id(vault.installation)])])
        try? await connected.api.client.auth.signOut(scope: .local)
        let finished = connected.outbox.pending.isEmpty && connected.outbox.rejected.isEmpty
        let account = me
        close()
        if finished { try? files.erase() }
        vault.remove(account)
        accounts = vault.accounts
        busy = false
    }

    // MARK: Changing

    @discardableResult
    func perform(_ action: () throws -> Void) -> Bool {
        do {
            try action()
            return true
        } catch {
            present(error)
            return false
        }
    }

    func change(_ action: (inout Workspace) throws -> Void) throws {
        guard !busy, var value = envelope, let files else { throw KindredError("The workspace is unavailable.") }
        let before = value.workspace
        try action(&value.workspace)
        if let connected { try connected.enqueue(WorkspaceChanges.operations(from: before, to: &value.workspace)) }
        value.revision = UUID()
        try files.save(value)
        envelope = value
    }

    /// Sends a decision the server must make first, then refreshes. Returns whether it was accepted.
    @discardableResult
    func submit(_ operations: [RemoteOperation]) async -> Bool {
        guard let connected else { return false }
        do {
            try await connected.commit(operations)
            return true
        } catch {
            present(error)
            return false
        }
    }

    func sync() async {
        guard let connected else { return }
        await connected.flush()
        await connected.load(.bootstrap)
        connected.refreshVisible(includingAccount: false)
    }

    /// Runs while the app is active: sends waiting changes and keeps presence current. It does not reload feeds.
    func heartbeat() async {
        guard let connected else { return }
        await connected.flush()
        if workspace.onboardingComplete, profile.presence != .invisible { await connected.touchPresence() }
    }

    func registerDevice(token: String?) {
        deviceToken = token ?? deviceToken
        guard let connected, let deviceToken else { return }
        let device = RemoteOperation("device.put", [
            "id": .id(vault.installation), "token": .string(deviceToken), "platform": .string(DeviceKind.current)
        ])
        perform { try connected.enqueue([device]) }
    }

    private func scheduleSave() {
        guard saveTask == nil else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    private func saveNow() {
        saveTask?.cancel()
        saveTask = nil
        if let envelope, let files { try? files.save(envelope) }
    }

    // MARK: Data and deletion

    func deleteWorkspace(appleCode: String? = nil) async -> Bool {
        guard !busy, let files else { return false }
        busy = true
        defer { busy = false }
        do {
            if let connected {
                struct Receipt: Decodable { let status: String? }
                var body: [String: JSONValue] = ["confirm": .string("DELETE")]
                if let appleCode { body["appleCode"] = .string(appleCode) }
                let _: Receipt = try await connected.api.send("account/delete", body)
                let account = me
                try? await connected.api.client.auth.signOut(scope: .local)
                close()
                vault.remove(account)
                accounts = vault.accounts
            } else {
                close()
            }
            try files.erase()
            return true
        } catch {
            present(error)
            return false
        }
    }

    func exportWorkspace() async throws -> URL {
        guard let files else { throw KindredError("Open a workspace before exporting.") }
        let content: Data, media: [BlockMedia]
        if let connected {
            let export = try await AccountExport.request(connected.api)
            (content, media) = (export.data, export.media)
        } else {
            let export = personalExport(workspace)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            (content, media) = (try encoder.encode(export), export.referencedMedia)
        }
        return try await write(content, media: media, in: files)
    }

    private func write(_ content: Data, media: [BlockMedia], in files: WorkspaceFiles) async throws -> URL {
        let session = sessionID
        let folder = files.directory.appendingPathComponent("Exports", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("Kindredly Data.json")
        do {
            try Data().write(to: url, options: .completeFileProtection)
            let output = try FileHandle(forWritingTo: url)
            defer { try? output.close() }
            try output.write(contentsOf: Data("{\"format\":1,\"workspace\":".utf8))
            try output.write(contentsOf: content)
            try output.write(contentsOf: Data(",\"media\":[".utf8))
            for (index, item) in media.enumerated() {
                try Task.checkCancellation()
                guard session == sessionID else { throw KindredError("The active workspace changed during export.") }
                let source = try await mediaURL(item, owned: true)
                guard session == sessionID else { throw KindredError("The active workspace changed during export.") }
                if index != 0 { try output.write(contentsOf: Data(",".utf8)) }
                try output.write(contentsOf: Data("{\"id\":\"\(item.id.uuidString)\",\"data\":\"".utf8))
                let input = try FileHandle(forReadingFrom: source)
                defer { try? input.close() }
                var remainder = Data()
                while let chunk = try input.read(upToCount: 196_608), !chunk.isEmpty {
                    try Task.checkCancellation()
                    guard session == sessionID else { throw KindredError("The active workspace changed during export.") }
                    remainder.append(chunk)
                    let full = remainder.count - remainder.count % 3
                    if full > 0 {
                        try output.write(contentsOf: Data(remainder.prefix(full)).base64EncodedData())
                        remainder.removeFirst(full)
                    }
                }
                try output.write(contentsOf: remainder.base64EncodedData())
                try output.write(contentsOf: Data("\"}".utf8))
            }
            try output.write(contentsOf: Data("]}".utf8))
            return url
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    private func personalExport(_ source: Workspace) -> Workspace {
        var export = source
        export.people = source.people.filter { $0.id == me }
        export.edges = source.edges.filter { $0.from == me || $0.to == me }
        export.posts = source.posts.filter { $0.author == me }
        export.comments = source.comments.filter { $0.author == me }
        export.messages = source.messages.filter { $0.author == me }
        export.conversations = []
        export.communities = []
        export.reactions = source.reactions.filter { $0.user == me }
        export.ballots = source.ballots.filter { $0.user == me }
        export.activities = source.activities.filter { $0.user == me }
        export.reports = source.reports.filter { $0.reporter == me }
        export.eventResponses = source.eventResponses.filter { $0.user == me }
        return export
    }

    // MARK: Media

    func importMedia(_ url: URL, allowed: [UTType]) throws -> BlockMedia {
        guard let files else { throw KindredError("Open your workspace before importing media.") }
        let item = try files.importMedia(url, allowed: allowed)
        if let connected {
            guard MediaRules.mimeType(for: item.contentType) != nil else {
                throw KindredError("Use a JPEG, PNG, HEIC, GIF, WebP, MP4, MOV, PDF, or plain text file.")
            }
            try connected.registerImport(item)
        }
        return item
    }

    func mediaURL(_ item: BlockMedia) async throws -> URL { try await mediaURL(item, owned: false) }

    private func mediaURL(_ item: BlockMedia, owned: Bool) async throws -> URL {
        guard let files else { throw KindredError("This attachment is unavailable.") }
        let url = files.url(for: item)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        guard let connected, owned || workspace.referencedMedia.contains(where: { $0.id == item.id }) else {
            throw KindredError("This attachment is unavailable.")
        }
        let session = sessionID
        let data = try await connected.api.download(item)
        guard session == sessionID, owned || workspace.referencedMedia.contains(where: { $0.id == item.id }) else {
            throw KindredError("This attachment is unavailable.")
        }
        try files.cache(data, for: item)
        return url
    }
}

extension KindredStore: ConnectedHost {
    func adopt(_ change: (inout Workspace) -> Void) {
        guard var value = envelope else { return }
        change(&value.workspace)
        value.revision = UUID()
        envelope = value
        vault.describe(profile)
        accounts = vault.accounts
        scheduleSave()
    }

    /// The server ended this session. Cached work and drafts stay on the device until the same person signs in again.
    func sessionEnded(_ message: String) {
        guard mode == .connected else { return }
        let account = me
        close()
        vault.remove(account)
        accounts = vault.accounts
        error = message
    }

    func changeRejected(_ reason: String) { error = reason }

    func scope(of channel: UUID) -> PostScope? {
        workspace.communities.first { $0.channels.contains { $0.id == channel } }.map { PostScope(community: $0.id, channel: channel) }
    }
}

enum AuthenticationMessage {
    /// Replaces service wording with something a person can act on. It never reveals whether an email has an account.
    static func readable(_ error: Error) -> Error {
        if let error = error as? URLError { return error.code == .cancelled ? CancellationError() : KindredError("Check your connection and try again.") }
        guard let error = error as? AuthError else { return error }
        switch error.errorCode.rawValue {
        case "invalid_credentials": return KindredError("That email and password don’t match an account.")
        case "email_not_confirmed": return KindredError("Confirm your email address first. Check your inbox for the link or code.")
        case "weak_password": return KindredError("Choose a stronger password with at least 10 characters, including letters and numbers.")
        case "same_password": return KindredError("Choose a password you haven’t used for this account.")
        case "otp_expired": return KindredError("That code is incorrect or has expired. Request a new one.")
        case "over_email_send_rate_limit", "over_request_rate_limit": return KindredError("Too many attempts. Wait a few minutes and try again.")
        case "user_banned": return KindredError("This account is unavailable.")
        case "provider_disabled", "email_provider_disabled": return KindredError("This sign-in method isn’t enabled for Kindredly yet.")
        case "email_address_invalid", "validation_failed": return KindredError("Enter a valid email address.")
        case "bad_code_verifier", "flow_state_not_found", "flow_state_expired":
            return KindredError("This link has expired or was opened on a different device. Request a new one.")
        default: return KindredError(error.message.isEmpty ? "Sign-in couldn’t be completed. Try again." : error.message)
        }
    }
}

/// Waits for the server to prepare the account's data file, then reads it.
enum AccountExport {
    private struct Job: Decodable { let status: String?; let path: String? }
    private struct File: Decodable { let data: JSONValue }

    static func request(_ api: KindredAPI) async throws -> (data: Data, media: [BlockMedia]) {
        var job: Job = try await api.send("account/export", ["action": .string("export")])
        for _ in 0..<45 {
            if job.status == "done", let path = job.path { return try await read(path, api) }
            if job.status == "failed" { throw KindredError("The export couldn’t be prepared. Try again later.") }
            try await Task.sleep(for: .seconds(2))
            job = try await api.send("account/export", ["action": .string("status")])
        }
        throw KindredError("Your export is still being prepared. Return to this screen in a few minutes.")
    }

    private static func read(_ path: String, _ api: KindredAPI) async throws -> (data: Data, media: [BlockMedia]) {
        let file = try Wire.decoder.decode(File.self, from: try await api.file(at: path))
        guard case let .array(items)? = file.data["media"] else { return (try Wire.encoder.encode(file.data), []) }
        let media = items.compactMap { item -> BlockMedia? in
            guard let id = item["id"]?.text.flatMap(UUID.init(uuidString:)), let name = item["filename"]?.text,
                  let type = item["contentType"]?.text else { return nil }
            return BlockMedia(id: id, filename: name, contentType: type)
        }
        return (try Wire.encoder.encode(file.data), media)
    }
}

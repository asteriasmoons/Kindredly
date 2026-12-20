import Foundation
import Observation
import Supabase

struct SectionState {
    var loading = false
    var loaded = false
    var failure: String?
    var cursor: PageCursor?
    var results = SectionResults()
}

/// Keeps one account's cached workspace and the server in step: loading, optimistic changes, uploads, and live updates.
@Observable
@MainActor
final class ConnectedSession {
    private(set) var sections: [RemoteSection: SectionState] = [:]
    private(set) var outbox: Outbox
    private(set) var offline = false
    private(set) var uploads: [UUID: Double] = [:]
    private(set) var typing: [ChatSpace: [UUID: Date]] = [:]
    private(set) var insights: [UUID: InsightReport] = [:]
    private(set) var invitations: [String: UUID] = [:]
    private(set) var sending = false

    @ObservationIgnored let api: KindredAPI
    @ObservationIgnored let account: UUID
    @ObservationIgnored private let files: WorkspaceFiles
    @ObservationIgnored weak var host: (any ConnectedHost)?
    @ObservationIgnored private var visible: [RemoteSection: Int] = [:]
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var loads: [RemoteSection: Task<Bool, Never>] = [:]
    @ObservationIgnored private var followingLoads: [RemoteSection: Task<Bool, Never>] = [:]
    @ObservationIgnored private var staleSections: Set<RemoteSection> = []
    @ObservationIgnored private var channels: [String: (channel: RealtimeChannelV2, listener: Task<Void, Never>)] = [:]
    @ObservationIgnored private var commits = 0
    @ObservationIgnored private var lastTyping: [ChatSpace: Date] = [:]
    @ObservationIgnored private var closed = false

    init(api: KindredAPI, account: UUID, files: WorkspaceFiles) throws {
        self.api = api
        self.account = account
        self.files = files
        outbox = try files.loadOutbox()
    }

    /// Changes waiting for the server. Autosaved drafts are not counted because they never need attention.
    var waiting: Int { outbox.pending.filter { !$0.isDraft }.count }

    func close() {
        closed = true
        flushTask?.cancel()
        refreshTask?.cancel()
        let open = channels.values
        channels = [:]
        for item in open { item.listener.cancel() }
        let client = api.client
        Task { await client.removeAllChannels() }
    }

    // MARK: Reading

    func state(_ section: RemoteSection) -> SectionState { sections[section] ?? SectionState() }

    /// Loads the newest page, or the next older page when `more` is true.
    ///
    /// A refresh that arrives while the same section is loading waits and then reads again, because the request under way
    /// may predate whatever prompted it. Refreshes that arrive together share that second read.
    @discardableResult
    func load(_ section: RemoteSection, more: Bool = false) async -> Bool {
        if let next = followingLoads[section] { return more ? false : await next.value }
        if let current = loads[section] {
            if more { return false }
            let next = Task {
                _ = await current.value
                followingLoads[section] = nil
                return await begin(section, after: nil)
            }
            followingLoads[section] = next
            return await next.value
        }
        let page = more ? state(section).cursor : nil
        guard !more || page != nil else { return false }
        return await begin(section, after: page)
    }

    private func begin(_ section: RemoteSection, after page: PageCursor?) async -> Bool {
        let task = Task {
            let finished = await fetch(section, after: page)
            loads[section] = nil
            return finished
        }
        loads[section] = task
        return await task.value
    }

    private func fetch(_ section: RemoteSection, after page: PageCursor?) async -> Bool {
        guard !closed else { return false }
        sections[section, default: SectionState()].loading = true
        sections[section]?.failure = nil
        defer { sections[section]?.loading = false }
        do {
            var response: ReadResponse
            // A page read while a change was being committed can be out of date, so read it again.
            var attempts = 0
            repeat {
                let started = commits
                response = try await api.read(section, after: page)
                if started == commits { break }
                attempts += 1
            } while attempts < 3
            guard !closed, !Task.isCancelled else { return false }
            let edits = UnconfirmedEdits(outbox.pending)
            host?.adopt { $0.merge(response, section: section, after: page, keeping: edits) }
            var state = state(section)
            state.loaded = true
            state.cursor = response.cursor
            state.results = page != nil ? SectionResults(posts: state.results.posts + response.results.posts,
                                                  people: state.results.people + response.results.people,
                                                  communities: state.results.communities + response.results.communities) : response.results
            sections[section] = state
            if let report = response.insights { insights[report.community] = report }
            if case let .invite(code) = section, let id = response.results.communities.first { invitations[code] = id }
            offline = false
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard !closed else { return false }
            let failure = error as? APIFailure
            offline = failure?.isOffline == true
            // Something created moments ago isn't on the server yet. Sending it refreshes this section.
            if failure?.isAccessLoss == true, let subject = section.subject, UnconfirmedEdits(outbox.pending).ids.contains(subject) { return false }
            sections[section]?.failure = failure?.message ?? "Kindredly sent a response this version can’t read. Check for an app update."
            if failure?.endsSession == true { host?.sessionEnded(failure!.message) }
            else if failure?.isAccessLoss == true && section.isScoped && page == nil { host?.adopt { $0.forget(section) } }
            return false
        }
    }

    /// Marks a section as on screen. Only visible sections subscribe to live updates.
    func appear(_ section: RemoteSection) async {
        visible[section, default: 0] += 1
        for topic in section.topics { subscribe(topic) }
        await load(section)
    }

    func disappear(_ section: RemoteSection) {
        visible[section, default: 1] -= 1
        guard visible[section] ?? 0 <= 0 else { return }
        visible[section] = nil
        let needed = Set(visible.keys.flatMap(\.topics))
        for topic in section.topics where !needed.contains(topic) { unsubscribe(topic) }
    }

    /// Called when the app becomes active, after a reconnection, and after changes commit.
    func refreshVisible(includingAccount: Bool) {
        schedule(Set(visible.keys).union(includingAccount ? [.bootstrap] : []))
    }

    private func schedule(_ items: Set<RemoteSection>) {
        staleSections.formUnion(items)
        guard refreshTask == nil, !staleSections.isEmpty else { return }
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, !Task.isCancelled else { return }
            let due = self.staleSections
            self.staleSections = []
            self.refreshTask = nil
            for section in due where section == .bootstrap || self.visible[section] != nil {
                await self.load(section)
            }
        }
    }

    // MARK: Changing

    /// Queues changes that are already visible in the app. They are stored on disk before this returns.
    func enqueue(_ operations: [RemoteOperation]) throws {
        guard !operations.isEmpty else { return }
        var next = outbox
        for start in stride(from: 0, to: operations.count, by: 100) {
            let batch = PendingMutation(operations: Array(operations[start..<min(start + 100, operations.count)]))
            // An unsent autosave is replaced by the newer one instead of sending every keystroke.
            if batch.isDraft, let key = batch.operations.first?.draftKey, batch.operations.count == 1,
               let index = next.pending.lastIndex(where: { $0.operations.count == 1 && $0.operations[0].draftKey == key }),
               !(sending && index == 0) {
                next.pending.remove(at: index)
            }
            next.pending.append(batch)
        }
        try store(next)
        scheduleFlush(after: operations.allSatisfy { $0.draftKey != nil } ? 1.5 : 0.1)
    }

    /// Sends changes that only the server can decide, such as claiming a username. Throws when they are refused.
    func commit(_ operations: [RemoteOperation]) async throws {
        await flush()
        guard outbox.pending.isEmpty else { throw APIFailure.offline }
        let mutation = PendingMutation(operations: operations)
        do { try await deliver(mutation) }
        catch let failure as APIFailure {
            if failure.endsSession { host?.sessionEnded(failure.message) }
            throw failure
        }
        commits += 1
        offline = false
        refreshVisible(includingAccount: true)
    }

    private struct Receipt: Decodable { let committed: Bool }

    private func deliver(_ mutation: PendingMutation) async throws {
        try await uploadFiles(for: mutation)
        let _: Receipt = try await api.send("mutate", ["id": .id(mutation.id), "operations": try .encoding(mutation.operations)])
    }

    private func scheduleFlush(after seconds: Double) {
        guard !closed else { return }
        flushTask?.cancel()
        flushTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            // Detach from this timer, so scheduling another one cannot cancel a request already on its way.
            Task { await self?.flush() }
        }
    }

    /// Sends queued changes in order. A temporary failure keeps the queue; a refusal moves the change to the review list.
    func flush() async {
        while sending && !closed { try? await Task.sleep(for: .milliseconds(50)) }
        guard !closed, !outbox.pending.isEmpty else { return }
        sending = true
        var confirmed = false, important = false
        defer {
            sending = false
            if confirmed { refreshVisible(includingAccount: important) }
        }
        while let mutation = outbox.pending.first, !closed {
            do {
                try await deliver(mutation)
                commits += 1
                confirmed = true
                offline = false
                important = important || !mutation.isDraft
                try finish(mutation, rejected: nil)
            } catch let failure as APIFailure where failure.endsSession {
                host?.sessionEnded(failure.message)
                return
            } catch let failure as APIFailure where failure.isTemporary {
                offline = failure.isOffline
                var next = outbox
                if let index = next.pending.firstIndex(where: { $0.id == mutation.id }) { next.pending[index].attempts += 1 }
                try? store(next)
                scheduleFlush(after: failure.retryAfter ?? min(120, pow(2, Double(min(mutation.attempts + 1, 7)))))
                return
            } catch is CancellationError {
                return
            } catch {
                let reason = error.localizedDescription
                try? finish(mutation, rejected: reason)
                // The optimistic change is undone by reloading what the server actually has.
                commits += 1
                confirmed = true
                important = true
                if !mutation.isDraft { host?.changeRejected(reason) }
            }
        }
    }

    private func finish(_ mutation: PendingMutation, rejected reason: String?) throws {
        var next = outbox
        next.pending.removeAll { $0.id == mutation.id }
        if let reason {
            let change = RejectedChange(mutation: mutation, reason: reason)
            if change.content != nil { next.rejected.append(change) }
            host?.adopt { $0.remove(creationsIn: mutation) }
        }
        try store(next)
    }

    func retry(_ change: RejectedChange) throws {
        var next = outbox
        next.rejected.removeAll { $0.id == change.id }
        next.pending.append(PendingMutation(operations: change.mutation.operations))
        try store(next)
        scheduleFlush(after: 0.1)
    }

    func discard(_ change: RejectedChange) throws {
        var next = outbox
        next.rejected.removeAll { $0.id == change.id }
        try store(next)
    }

    private func store(_ value: Outbox) throws {
        try files.saveOutbox(value)
        outbox = value
    }

    // MARK: Media

    func registerImport(_ item: BlockMedia) throws {
        var next = outbox
        next.uploads.append(item)
        try store(next)
    }

    private func uploadFiles(for mutation: PendingMutation) async throws {
        guard !outbox.uploads.isEmpty else { return }
        let referenced = mutation.operations.reduce(into: Set<UUID>()) { $0.formUnion($1.data.identifiers) }
        for item in outbox.uploads where referenced.contains(item.id) {
            let file = files.url(for: item)
            guard FileManager.default.fileExists(atPath: file.path) else {
                throw APIFailure(status: 422, code: "missing_file", message: "“\(item.filename)” is no longer on this device. Attach it again.")
            }
            uploads[item.id] = 0
            defer { uploads[item.id] = nil }
            try await api.upload(item, from: file) { [weak self] in
                if self?.uploads[item.id] != nil { self?.uploads[item.id] = $0 }
            }
            var next = outbox
            next.uploads.removeAll { $0.id == item.id }
            try store(next)
        }
    }

    // MARK: Live updates

    func startListening() { subscribe("kindredly:account:" + account.uuidString.lowercased()) }

    private func subscribe(_ topic: String) {
        guard !closed, channels[topic] == nil else { return }
        let channel = api.client.channel(topic) { $0.isPrivate = true }
        let changes = channel.broadcastStream(event: "changed")
        let signals = channel.broadcastStream(event: "typing")
        let statuses = channel.statusChange
        let listener = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                group.addTask { @MainActor in for await _ in changes { self?.changed(topic) } }
                group.addTask { @MainActor in for await message in signals { self?.typed(topic, message) } }
                group.addTask { @MainActor in
                    var connected = false
                    for await status in statuses where status == .subscribed {
                        // Events sent while disconnected are not replayed, so reload whenever the connection returns.
                        if connected { self?.refreshVisible(includingAccount: true) }
                        connected = true
                    }
                }
                group.addTask { await Self.keepJoined(channel) }
            }
        }
        channels[topic] = (channel, listener)
    }

    /// Joins a channel and joins again whenever it closes. The client library rejoins after most reconnects, but a channel
    /// that closes while one is in progress would otherwise stay silent until the screen is reopened.
    private nonisolated static func keepJoined(_ channel: RealtimeChannelV2) async {
        var pause = 1.0
        while !Task.isCancelled {
            if (try? await channel.subscribeWithError()) != nil { pause = 1 }
            for await status in channel.statusChange where status == .unsubscribed { break }
            try? await Task.sleep(for: .seconds(pause))
            pause = min(pause * 2, 60)
        }
    }

    private func unsubscribe(_ topic: String) {
        guard let item = channels.removeValue(forKey: topic) else { return }
        item.listener.cancel()
        let client = api.client
        Task { await client.removeChannel(item.channel) }
    }

    private func changed(_ topic: String) {
        if topic.hasPrefix("kindredly:account:") { return schedule([.bootstrap]) }
        schedule(Set(visible.keys.filter { $0.topics.contains(topic) }))
    }

    private func typed(_ topic: String, _ message: JSONObject) {
        guard let payload = message["payload"]?.objectValue ?? Optional(message),
              let actor = payload["actor"]?.stringValue.flatMap(UUID.init(uuidString:)), actor != account,
              let id = topic.split(separator: ":").last.flatMap({ UUID(uuidString: String($0)) }) else { return }
        let space = visible.keys.compactMap { section -> ChatSpace? in
            switch section {
            case .chat(id): return .direct(id)
            case .channel(id): return host?.scope(of: id).map(ChatSpace.channel)
            default: return nil
            }
        }.first
        guard let space else { return }
        if payload["active"]?.boolValue == true {
            let expiry = Date().addingTimeInterval(6)
            typing[space, default: [:]][actor] = expiry
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(6.2))
                if self?.typing[space]?[actor] == expiry { self?.typing[space]?[actor] = nil }
            }
        } else { typing[space]?[actor] = nil }
    }

    /// Tells other participants that this person is writing, at most once every four seconds.
    func sendTyping(in space: ChatSpace) {
        guard !offline, Date().timeIntervalSince(lastTyping[space] ?? .distantPast) > 4 else { return }
        lastTyping[space] = Date()
        let fields: [String: JSONValue]
        switch space {
        case let .direct(id): fields = ["scope": .string("chat"), "id": .id(id), "active": .bool(true)]
        case let .channel(scope): fields = ["scope": .string("channel"), "id": .id(scope.channel), "active": .bool(true)]
        }
        Task { let _: JSONValue? = try? await api.send("typing", fields) }
    }

    /// Refreshes the server's last-active time without adding to the change queue.
    func touchPresence() async {
        let operation = RemoteOperation("presence.touch", [:])
        let _: Receipt? = try? await api.send("mutate", ["id": .id(UUID()), "operations": (try? .encoding([operation])) ?? .null])
    }
}

/// What the session needs from the store that owns the visible workspace.
@MainActor
protocol ConnectedHost: AnyObject {
    func adopt(_ change: (inout Workspace) -> Void)
    func sessionEnded(_ message: String)
    func changeRejected(_ reason: String)
    func scope(of channel: UUID) -> PostScope?
}

extension Workspace {
    /// Removes items that exist only because of a change the server refused. Refreshing restores everything else.
    mutating func remove(creationsIn mutation: PendingMutation) {
        for operation in mutation.operations {
            guard let id = operation.data["id"]?.text.flatMap(UUID.init(uuidString:)) else { continue }
            switch operation.op {
            case "post.put" where operation.data["baseRevision"] == .null: posts.removeAll { $0.id == id }
            case "message.put" where operation.data["baseEditedAt"] == .null: messages.removeAll { $0.id == id && $0.editedAt == nil }
            case "comment.put": comments.removeAll { $0.id == id && $0.editedAt == nil }
            case "reaction.put": reactions.removeAll { $0.id == id }
            case "poll.vote": ballots.removeAll { $0.id == id }
            case "community.create": communities.removeAll { $0.id == id }
            case "chat.put" where operation.data["participants"] != nil: conversations.removeAll { $0.id == id }
            case "report.put": reports.removeAll { $0.id == id }
            default: break
            }
        }
    }
}

import SwiftUI

struct SettingsScreen: View {
    @Environment(KindredStore.self) private var store
    @State private var deleting = false
    @State private var deleteText = ""
    @State private var exported: URL?
    @State private var exporting = false
    @State private var deleteError: String?
    @State private var changingPassword = false
    @State private var apple = AppleConfirmation()

    var body: some View {
        Form {
            Section("Workspace") {
                LabeledContent("Mode", value: store.mode?.rawValue ?? "")
                if let connected = store.connected {
                    Text(store.syncStatus).font(.subheadline).foregroundStyle(.secondary)
                    Button("Refresh now") { Task { await store.sync() } }.disabled(connected.sending)
                    NavigationLink { UnsentChanges() } label: {
                        LabeledContent("Unsent changes", value: "\(connected.waiting + connected.outbox.rejected.count)")
                    }
                }
                NavigationLink(value: KindredRoute.bookmarks) { AssetLabel("Bookmarks", "bookmark") }
                NavigationLink(value: KindredRoute.activity) { AssetLabel("Notifications", "bellfill") }
                Button(store.mode == .preview ? "Exit local preview" : "Sign out") { Task { await store.signOut() } }.disabled(store.busy)
            }
            if store.connected != nil { account }
            Section("Appearance") {
                Picker("Appearance", selection: preference(\.appearance)) {
                    ForEach(AppearanceMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Picker("Accent", selection: preference(\.accent)) {
                    ForEach(KindredPalette.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Toggle("Tint conversation background", isOn: preference(\.chatTint))
            }
            Section("Privacy") {
                Picker("Default post audience", selection: preference(\.defaultAudience)) {
                    ForEach(PostAudience.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                if store.connected != nil {
                    Toggle("Show my followers and connections", isOn: Binding(
                        get: { store.workspace.preferences.showRelationships ?? true },
                        set: { value in store.perform { try store.change { $0.preferences.showRelationships = value } } }
                    ))
                }
                NavigationLink("Blocked and muted accounts") { SafetySettings() }
                NavigationLink("Edit privacy and contact preferences") {
                    ProfileEditor(person: store.profile)
                }
            }
            Section("In-app notifications") {
                ForEach(NotificationCategory.allCases, id: \.self) { category in
                    Toggle(category.rawValue, isOn: Binding(
                        get: { !store.workspace.preferences.disabledNotifications.contains(category) },
                        set: { enabled in store.perform {
                            try store.change {
                                if enabled { $0.preferences.disabledNotifications.remove(category) }
                                else { $0.preferences.disabledNotifications.insert(category) }
                            }
                        } }
                    ))
                }
            }
            Section("Data") {
                if let exported { ShareLink(item: exported) { AssetLabel("Share data export", "docsdownload") } }
                Button(exported == nil ? "Prepare data export" : "Refresh data export") {
                    Task {
                        exporting = true
                        defer { exporting = false }
                        do {
                            let file = try await store.exportWorkspace()
                            if let exported { try? FileManager.default.removeItem(at: exported) }
                            exported = file
                        } catch { store.present(error) }
                    }
                }.disabled(exporting)
                if exporting { ProgressView("Preparing export…") }
                if store.connected != nil { NavigationLink("Copy from an earlier workspace") { LegacyImportScreen() } }
                Button(store.mode == .preview ? "Delete preview data" : "Delete account", role: .destructive) {
                    deleteText = ""
                    deleteError = nil
                    deleting = true
                }
            }
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $deleting) {
            NavigationStack {
                Form {
                    Text(store.mode == .preview ? "This erases the local preview workspace and its attachments." : "This permanently deletes your Kindredly account, posts, messages, and attachments from the server and this device. A community you own passes to its longest-standing member, or is removed if nobody else is in it. An earlier iCloud workspace isn’t changed.")
                    TextField("Type DELETE", text: $deleteText).textInputAutocapitalization(.characters).autocorrectionDisabled()
                    Button("Delete permanently", role: .destructive) {
                        Task {
                            do {
                                // Apple requires its sign-in permission to be revoked along with the account.
                                let code = store.mode == .connected && store.usesApple ? try await apple.code() : nil
                                if await store.deleteWorkspace(appleCode: code) { deleting = false }
                                else { deleteError = store.error; store.error = nil }
                            } catch is CancellationError {
                            } catch { deleteError = error.localizedDescription }
                        }
                    }.disabled(deleteText != "DELETE" || store.busy)
                    if let deleteError { Text(deleteError).foregroundStyle(.red) }
                }
                .navigationTitle(store.mode == .preview ? "Delete workspace" : "Delete account")
                .toolbar { kindredClose { if !store.busy { deleting = false } } }
                .interactiveDismissDisabled(store.busy)
            }
        }
        .adaptiveModal(isPresented: $changingPassword) { PasswordEditor() }
    }

    private var account: some View {
        Section("Account") {
            if let email = store.email { LabeledContent("Email", value: email) }
            if store.usesApple { LabeledContent("Sign in with Apple", value: "Connected") }
            if store.email != nil { Button(store.usesPassword ? "Change password" : "Add a password") { changingPassword = true } }
            NavigationLink("Signed-in devices") { SessionsScreen() }
            ForEach(store.accounts.filter { $0.id != store.me }) { other in
                Button("Switch to \(other.handle.isEmpty ? other.email ?? "another account" : "@" + other.handle)") {
                    Task { await store.switchAccount(to: other.id) }
                }
            }
            Button("Add another account") { store.leaveWorkspace() }
        }
    }

    private func preference<Value>(_ key: WritableKeyPath<Preferences, Value>) -> Binding<Value> {
        Binding(get: { store.workspace.preferences[keyPath: key] }, set: { value in
            store.perform { try store.change { $0.preferences[keyPath: key] = value } }
        })
    }
}

private struct SafetySettings: View {
    @Environment(KindredStore.self) private var store

    var body: some View {
        List {
            Section("Blocked") {
                if store.workspace.blocks.isEmpty { Text("No blocked accounts").foregroundStyle(.secondary) }
                ForEach(store.workspace.people.filter { store.workspace.blocks.contains($0.id) }) { person in
                    HStack {
                        Text(person.name)
                        Spacer()
                        Button("Unblock") { store.perform { try store.setBlock(person.id, blocked: false) } }
                    }
                }
            }
            Section("Muted") {
                if store.workspace.mutes.isEmpty { Text("No muted accounts").foregroundStyle(.secondary) }
                ForEach(store.workspace.people.filter { store.workspace.mutes.contains($0.id) }) { person in
                    HStack {
                        Text(person.name)
                        Spacer()
                        Button("Unmute") { store.perform { try store.setMute(person.id, muted: false) } }
                    }
                }
            }
        }.navigationTitle("Blocked and muted")
    }
}

struct BookmarksScreen: View {
    @Environment(KindredStore.self) private var store
    @State private var selected: UUID?
    @State private var editing: BookmarkCollection?
    @State private var name = ""
    @State private var showEditor = false
    @State private var ordering = false
    @State private var confirmDelete = false

    var body: some View {
        PageContent {
            SectionStatus(section: .bookmarks)
            Picker("Collection", selection: $selected) {
                Text("All bookmarks").tag(UUID?.none)
                ForEach(store.workspace.collections) { Text($0.name).tag(Optional($0.id)) }
            }.pickerStyle(.menu)
            let ids = selected.flatMap { id in store.workspace.collections.first(where: { $0.id == id })?.posts }
                ?? Array(store.workspace.saved)
            let posts = ids.compactMap { store.workspace.post($0) }.filter(store.canRead).sorted { $0.createdAt > $1.createdAt }
            if posts.isEmpty && !store.awaiting(.bookmarks) { KindredEmpty(title: "No saved posts", detail: "Use the bookmark action on a post to keep it here.", icon: "bookmark") }
            ForEach(posts) { PostCard(post: $0) }
            LoadMore(section: .bookmarks)
        }.navigationTitle("Bookmarks").navigationBarTitleDisplayMode(.inline)
        .connected(to: .bookmarks)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("New collection") { editing = nil; name = ""; showEditor = true }
                    Button("Reorder collections") { ordering = true }.disabled(store.workspace.collections.count < 2)
                    if let selected, let collection = store.workspace.collections.first(where: { $0.id == selected }) {
                        Button("Rename collection") { editing = collection; name = collection.name; showEditor = true }
                        Button("Remove collection", role: .destructive) { confirmDelete = true }
                    }
                } label: { AssetIcon("menumore").frame(minWidth: 44, minHeight: 44) }.accessibilityLabel("Manage collections")
            }
        }
        .alert(editing == nil ? "New collection" : "Rename collection", isPresented: $showEditor) {
            TextField("Name", text: $name)
            Button("Cancel", role: .cancel) {}
            Button("Save") { save() }
        }
        .confirmationDialog("Remove this collection?", isPresented: $confirmDelete) {
            Button("Remove collection", role: .destructive) {
                guard let selected else { return }
                if store.perform({ try store.change { $0.collections.removeAll { $0.id == selected } } }) { self.selected = nil }
            }
        } message: { Text("You’ll still find its posts in All bookmarks.") }
        .sheet(isPresented: $ordering) {
            NavigationStack {
                List {
                    ForEach(store.workspace.collections) { Text($0.name) }
                        .onMove { source, destination in
                            store.perform { try store.change { $0.collections.move(fromOffsets: source, toOffset: destination) } }
                        }
                }.environment(\.editMode, .constant(.active))
                    .navigationTitle("Reorder collections")
                    .toolbar { kindredClose { ordering = false } }
            }
        }
    }

    private func save() {
        store.perform {
            let value = name.cleaned
            guard (1...50).contains(value.count),
                  !store.workspace.collections.contains(where: { $0.id != editing?.id && $0.name.searchKey == value.searchKey })
            else { throw KindredError("Enter a distinct collection name up to 50 characters.") }
            try store.change { workspace in
                if let index = workspace.collections.firstIndex(where: { $0.id == editing?.id }) {
                    workspace.collections[index].name = value
                } else {
                    workspace.collections.append(BookmarkCollection(name: value))
                }
            }
        }
    }
}

struct ActivityScreen: View {
    @Environment(KindredStore.self) private var store
    @State private var selection: NotificationCategory?

    private var activities: [ActivityItem] {
        store.workspace.activities.filter { item in
            item.user == store.me && !store.workspace.preferences.disabledNotifications.contains(item.category) &&
            (selection == nil || selection == item.category) &&
            (item.actor.map { !store.workspace.blocks.contains($0) && !store.workspace.mutes.contains($0) } ?? true) &&
            (item.target.map(store.canSee) ?? true)
        }.sorted { $0.createdAt > $1.createdAt }
    }

    var body: some View {
        PageContent {
            Picker("Notification type", selection: $selection) {
                Text("All activity").tag(NotificationCategory?.none)
                ForEach(NotificationCategory.allCases, id: \.self) { Text($0.rawValue).tag(Optional($0)) }
            }
            SectionStatus(section: .bootstrap)
            if activities.isEmpty && !store.awaiting(.bootstrap) { KindredEmpty(title: "You’re all caught up", detail: "Messages, mentions, and other activity will appear here.", icon: "bellfill") }
            ForEach(activities) { item in
                if let route = route(for: item) {
                    NavigationLink(value: route) { row(item) }
                        .buttonStyle(.plain)
                        .simultaneousGesture(TapGesture().onEnded { mark(item.id) })
                } else {
                    Button { mark(item.id) } label: { row(item) }.buttonStyle(.plain)
                }
            }
        }
        .refreshable { await store.sync() }
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Mark all read") { mark(nil) }.disabled(!activities.contains { !$0.read })
            }
        }
    }

    private func mark(_ id: UUID?) {
        let visible = Set(activities.map(\.id))
        store.perform {
            try store.change { data in
                for index in data.activities.indices where visible.contains(data.activities[index].id) && (id == nil || id == data.activities[index].id) {
                    data.activities[index].read = true
                }
            }
        }
    }

    private func row(_ item: ActivityItem) -> some View {
        HStack(spacing: 10) {
            if let actor = item.actor, let person = store.workspace.person(actor) { KindredAvatar(person) }
            else { AssetIcon("bellfill") }
            VStack(alignment: .leading, spacing: 4) {
                Text([item.actor.flatMap { store.workspace.person($0)?.name }, item.action].compactMap { $0 }.joined(separator: " "))
                    .font(.subheadline.weight(item.read ? .regular : .semibold))
                Text(item.createdAt, style: .relative).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !item.read { Circle().fill(.tint).frame(width: 7, height: 7).accessibilityLabel("Unread") }
        }.kindredCard(padding: 12)
    }

    private func route(for item: ActivityItem) -> KindredRoute? {
        guard let target = item.target else { return nil }
        switch target.kind {
        case .person: return item.action.contains("request") ? .requests : .person(target.id)
        case .post: return .post(target.id)
        case .conversation: return .chat(target.id)
        case .community: return .community(target.id)
        default: return nil
        }
    }
}
